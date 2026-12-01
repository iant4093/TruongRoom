import AppKit
import Observation
import PhotoApplication
import PhotoContracts
import PhotoDomain
import UniformTypeIdentifiers

/// The Develop left panel's Presets section (S22a; documents 02, 12, 32, 33; ADR-018, ADR-049,
/// ADR-054.1): import, list by group, favorites, rename, delete, the capability report, hover
/// preview and apply.
///
/// - **Import** goes through the real open panel (`.xmp` files and `.zip` packs) and the
///   two-step ``PresetImportCoordinator``; the report sheet names every file and can be saved as
///   CSV. Nothing is registered before the commit, and a failed import changes nothing.
/// - **Hover** (150 ms dwell, or keyboard focus) shows the photo's head recipe plus the preset's
///   *supported* settings as a transient frame with a "Preview … not applied" banner. It never
///   creates a command, checkpoint, history event or revision.
/// - **Click** applies a fully supported preset as one history step. A partial or adaptive preset
///   is never applied by a plain click: "Apply supported settings only" lists what is left out
///   first. A preset with nothing this build can apply says so and offers its report.
///
/// The app ships no preset of its own (ADR-018): the list holds only what the user imported.
@MainActor
@Observable
final class PresetsPanelController {
    struct Group: Identifiable {
        let name: String
        let isFavorites: Bool
        /// The presets with no group of their own or of the group "User Presets" (one list, ADR-121 item 5).
        var isUngrouped = false
        let presets: [PresetRecord]
        /// A group name never holds a control character (``PresetIdentity/displayText(_:)``), so
        /// these never equal a real group's name.
        var id: String { isFavorites ? "\u{1}favorites" : (isUngrouped ? "\u{1}ungrouped" : name) }
    }

    /// One displayed row. A favorite is listed twice (in Favorites and in its own group), so the
    /// keyboard moves over rows, not over presets.
    struct RowKey: Hashable, Sendable {
        let presetID: PresetID
        let inFavorites: Bool
    }

    struct ReportSheet: Identifiable {
        let preset: PresetRecord
        let report: PresetCompatibilityReport
        /// "for the open photo" or "without a photo (per-photo dependencies are not resolved)".
        let scope: String
        var id: PresetID { preset.presetID }
    }

    struct SupportedOnlyPrompt: Identifiable {
        let preset: PresetRecord
        let report: PresetCompatibilityReport
        let application: PresetApplication
        let variantID: VariantID
        var id: PresetID { preset.presetID }
    }

    static let favoritesTitle = "Favorites"
    static let ungroupedTitle = PresetGroupName.userPresets

    let library: PresetImportCoordinator
    /// A nonmodal note under the list (why a click did nothing, a failed change).
    private(set) var notice: String?
    /// The preset the last notice is about (its report is one click away).
    private(set) var noticePreset: PresetRecord?
    var reportSheet: ReportSheet?
    var supportedOnlyPrompt: SupportedOnlyPrompt?
    /// The preset whose hover preview is on the canvas.
    private(set) var previewedPresetID: PresetID?
    /// The row the arrow keys are on while the list has keyboard focus (S22a phase-1 decision:
    /// keyboard efficiency is a product invariant). Nil when the list has no keyboard row.
    private(set) var keyboardRow: RowKey?
    /// S22c: New Preset…, Update with Current Settings… and Export… (set by the composition root).
    @ObservationIgnored var dialogs: PresetDialogsController?

    @ObservationIgnored private let develop: DevelopController
    @ObservationIgnored private let workspaces: WorkspaceController
    @ObservationIgnored private let ledger: FrameLedger?
    @ObservationIgnored private var hover = PresetHoverPreview()
    @ObservationIgnored private var dwellTask: Task<Void, Never>?
    @ObservationIgnored private var hoverSerial = 0

    init(library: PresetImportCoordinator, develop: DevelopController, workspaces: WorkspaceController, ledger: FrameLedger?) {
        self.library = library
        self.develop = develop
        self.workspaces = workspaces
        self.ledger = ledger
        develop.onPresetPreviewEnded = { [weak self] in self?.previewEndedByDevelop() }
    }

    // MARK: List

    /// Favorites first (a favorite also stays in its own group, as in Lightroom Classic), then
    /// the groups by name; presets without a group are "User Presets".
    ///
    /// ADR-121 item 5 (review B1 finding 22d): as in Lightroom Classic, presets without a group and
    /// presets of a group named "User Presets" (any case) are **one** list, "User Presets"
    /// (``PresetGroupName``); the registry compares groups the same way, so that list never holds
    /// two presets of the same name.
    var groups: [Group] {
        let visible = library.snapshot.visible
        var result: [Group] = []
        let favorites = visible.filter(\.favorite)
        if !favorites.isEmpty { result.append(Group(name: Self.favoritesTitle, isFavorites: true, presets: favorites)) }
        // The key of the ungrouped list cannot be a group name (no control character in one).
        let ungroupedKey = "\u{1}ungrouped"
        var order: [String] = []
        var members: [String: [PresetRecord]] = [:]
        for preset in visible {
            let key = PresetGroupName.key(preset.group).isEmpty ? ungroupedKey : preset.group
            if members[key] == nil { order.append(key) }
            members[key, default: []].append(preset)
        }
        for key in order {
            if key == ungroupedKey {
                result.append(Group(name: Self.ungroupedTitle, isFavorites: false, isUngrouped: true, presets: members[key] ?? []))
            } else {
                result.append(Group(name: key, isFavorites: false, presets: members[key] ?? []))
            }
        }
        return result
    }

    func summary(of preset: PresetRecord) -> PresetClassificationSummary? {
        preset.currentVersion?.classification(for: library.capabilityHash)
    }

    /// The second line of a row: the stored outcome for this build, in words (never color only).
    func statusText(of preset: PresetRecord) -> String {
        if library.unreadable.contains(preset.presetID) { return "The stored preset file is missing or damaged" }
        return summary(of: preset)?.listText ?? "Not classified for this build"
    }

    /// `outcome=partial applicable=0 settings=3 corrections=0 preview=none version=<uuid>` for the UI tests.
    func accessibilityValue(of preset: PresetRecord) -> String {
        let summary = summary(of: preset)
        return [
            "outcome=\(summary?.outcome.rawValue ?? "unclassified")",
            "applicable=\(summary?.applicable ?? 0)",
            "settings=\(summary?.counts.settings ?? 0)",
            "corrections=\(summary?.corrections ?? 0)",
            "preview=\(previewedPresetID == preset.presetID ? "shown" : "none")",
            "favorite=\(preset.favorite)",
            "version=\(preset.currentVersionID)",
        ].joined(separator: " ")
    }

    // MARK: Keyboard (↑/↓ move between rows and preview at once, Return applies, Esc ends the preview)

    /// The rows in display order (Favorites first, then the groups).
    var keyboardRows: [RowKey] {
        groups.flatMap { group in group.presets.map { RowKey(presetID: $0.presetID, inFavorites: group.isFavorites) } }
    }

    func isKeyboardRow(_ preset: PresetRecord, inFavorites: Bool) -> Bool {
        keyboardRow == RowKey(presetID: preset.presetID, inFavorites: inFavorites)
    }

    /// ↑ (`delta` −1) or ↓ (+1) while the list has keyboard focus: the next row becomes the keyboard
    /// row and its preview is shown at once (no dwell, S22 brief section 8). The first press with
    /// no keyboard row starts at the first (↓) or last (↑) row; the ends do not wrap.
    func moveKeyboardRow(by delta: Int) {
        let rows = keyboardRows
        guard !rows.isEmpty else { return }
        let target: Int
        if let current = keyboardRow, let index = rows.firstIndex(of: current) {
            target = min(max(index + delta, 0), rows.count - 1)
        } else {
            target = delta >= 0 ? 0 : rows.count - 1
        }
        let row = rows[target]
        guard row != keyboardRow else { return }
        keyboardRow = row
        guard let preset = library.snapshot.visible.first(where: { $0.presetID == row.presetID }) else { return }
        ledger?.record("presetKey", ["preset": row.presetID.description, "favorites": row.inFavorites, "index": target])
        perform(hover.focus(preset.presetID), preset: preset)
    }

    /// Return on the keyboard row: the same as a click on it.
    func activateKeyboardRow() {
        guard let row = keyboardRow, let preset = library.snapshot.visible.first(where: { $0.presetID == row.presetID }) else { return }
        clicked(preset)
    }

    /// A click on a row makes it the keyboard row, without a preview (the click applies).
    func setKeyboardRow(_ preset: PresetRecord, inFavorites: Bool) {
        keyboardRow = RowKey(presetID: preset.presetID, inFavorites: inFavorites)
    }

    /// The list gained or lost keyboard focus. Losing it ends a preview (S22 brief section 8:
    /// "focus change … cancels it") and forgets the keyboard row.
    /// The presets list has keyboard focus: its ↑/↓ move the keyboard row, so the Develop key router leaves
    /// them to it instead of stepping the selected slider (keymap pass, ADR-090.3).
    @ObservationIgnored private(set) var listHasFocus = false

    func listFocusChanged(_ focused: Bool) {
        listHasFocus = focused
        guard !focused else { return }
        keyboardRow = nil
        cancelHover(reason: "focus")
    }

    func dismissNotice() {
        notice = nil
        noticePreset = nil
    }

    // MARK: Import

    /// Develop ▸ Presets ▸ + and File ▸ Import Develop Presets…: the real open panel.
    func importWithPanel() {
        guard library.importBlockedReason == nil else {
            notice = library.importBlockedReason
            return
        }
        cancelHover(reason: "import")
        let panel = NSOpenPanel()
        panel.identifier = NSUserInterfaceItemIdentifier("presets.importPanel")
        panel.title = "Import Develop Presets"
        panel.message = "Choose Lightroom-format .xmp develop presets or .zip preset packs"
        panel.prompt = "Import"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = false
        panel.allowedContentTypes = [UTType(filenameExtension: "xmp"), UTType.zip].compactMap { $0 }
        UITestPanels.prepare(panel)
        let handle: @MainActor (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK, !panel.urls.isEmpty, UITestPanels.accepts(panel.urls) else { return }
            let urls = panel.urls
            self.ledger?.record("presetImportChosen", ["files": urls.count])
            Task { await self.library.importFiles(urls) }
        }
        if let window = develop.canvas.window ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window) { response in MainActor.assumeIsolated { handle(response) } }
        } else {
            handle(panel.runModal())
        }
    }

    /// Save Report as CSV… (file names only, never paths).
    func saveReportCSV(_ report: PresetImportReport) {
        let panel = NSSavePanel()
        panel.identifier = NSUserInterfaceItemIdentifier("presets.reportSavePanel")
        panel.title = "Save Import Report"
        panel.nameFieldStringValue = "Preset Import Report.csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.canCreateDirectories = true
        UITestPanels.prepare(panel)
        let save: @MainActor (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url, UITestPanels.accepts(url) else { return }
            do {
                try Data(report.csv.utf8).write(to: url, options: .atomic)
                self?.ledger?.record("presetReportSaved", ["rows": report.rows.count])
            } catch {
                self?.notice = "The report couldn't be saved there."
            }
        }
        // The report sheet is attached to the window, so this panel is application-modal.
        save(panel.runModal())
    }

    // MARK: Capability report

    func showReport(for preset: PresetRecord) {
        cancelHover(reason: "report")
        let destination = workspaces.active == .develop ? develop.presetDestination : nil
        Task {
            switch await library.report(for: preset, destination: destination) {
            case .success(let report):
                reportSheet = ReportSheet(
                    preset: preset, report: report,
                    scope: destination == nil ? "without a photo (per-photo dependencies are not resolved)" : "for the open photo"
                )
            case .failure(let error):
                show(PresetImportCoordinator.message(for: error), about: preset)
            }
        }
    }

    // MARK: Apply

    /// A click (or Return) on a preset row.
    func clicked(_ preset: PresetRecord) {
        cancelHover(reason: "click")
        dismissNotice()
        guard let variant = develop.activeVariant else { return show("Open a photo to apply a preset.", about: nil) }
        if let reason = develop.presetBlockedReason { return show(reason, about: nil) }
        let destination = develop.presetDestination
        Task {
            let result = await library.report(for: preset, destination: destination)
            // The photo may have changed while the report was read.
            guard develop.activeVariant == variant, let base = develop.presetBaseRecipe else { return }
            switch result {
            case .failure(let error):
                show(PresetImportCoordinator.message(for: error), about: preset)
            case .success(let report):
                let decision = PresetApplyCoordinator.decide(preset: preset, report: report, base: base, variantID: variant,
                                                             frame: develop.presetFrame)
                ledger?.record("presetClick", [
                    "preset": preset.presetID.description, "variant": variant.description, "outcome": report.outcome.rawValue,
                    "applicable": report.applicableCount, "decision": Self.name(of: decision),
                ])
                switch decision {
                case .apply(let application):
                    submit(application, to: variant, preset: preset)
                case .confirmSupportedOnly(let application):
                    supportedOnlyPrompt = SupportedOnlyPrompt(preset: preset, report: report, application: application, variantID: variant)
                case .unchanged(let text), .blocked(let text):
                    show(text, about: preset)
                }
            }
        }
    }

    /// The user chose "Apply Supported Settings Only" in the sheet.
    func confirmSupportedOnly(_ prompt: SupportedOnlyPrompt) {
        supportedOnlyPrompt = nil
        // Generation and dependencies are checked again (document 32): the same photo must still be open.
        guard develop.activeVariant == prompt.variantID else {
            return show("Another photo is open now; the preset was not applied.", about: prompt.preset)
        }
        submit(prompt.application, to: prompt.variantID, preset: prompt.preset)
    }

    private func submit(_ application: PresetApplication, to variant: VariantID, preset: PresetRecord) {
        guard develop.activeVariant == variant else { return }
        if develop.applyPreset(application) == nil {
            show(develop.presetBlockedReason ?? "The preset couldn't be applied now; nothing was changed.", about: preset)
        }
    }

    private func show(_ text: String, about preset: PresetRecord?) {
        notice = text
        noticePreset = preset
    }

    /// S22c: a note under the list from the preset dialogs (created, updated, why not).
    func showNotice(_ text: String, about preset: PresetRecord? = nil) {
        show(text, about: preset)
    }

    /// S22c: a preset dialog opens: the hover preview ends and the old note goes.
    func prepareForDialog() {
        cancelHover(reason: "dialog")
        dismissNotice()
    }

    private static func name(of decision: PresetApplyDecision) -> String {
        switch decision {
        case .apply: "apply"
        case .confirmSupportedOnly: "confirmSupportedOnly"
        case .unchanged: "unchanged"
        case .blocked: "blocked"
        }
    }

    // MARK: Registry operations

    func toggleFavorite(_ preset: PresetRecord) {
        Task {
            if let failure = await library.setFavorite(preset.presetID, !preset.favorite) { show(failure, about: preset) }
        }
    }

    func rename(_ preset: PresetRecord) {
        cancelHover(reason: "rename")
        let alert = NSAlert()
        alert.messageText = "Rename Preset"
        alert.informativeText = "The name is only how the preset is listed; its settings are not changed."
        let field = NSTextField(string: preset.name)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 22)
        field.setAccessibilityIdentifier("presets.rename.field")
        alert.accessoryView = field
        alert.addButton(withTitle: "Rename").setAccessibilityIdentifier("presets.rename.confirm")
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.setAccessibilityIdentifier("presets.rename.cancel")
        cancel.keyEquivalent = "\u{1b}"
        alert.window.setAccessibilityIdentifier("presets.renameAlert")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue
        Task {
            if let failure = await library.rename(preset.presetID, to: name) { show(failure, about: preset) }
        }
    }

    /// Delete asks first. The preset leaves the list; its stored bytes stay, so photos it was
    /// applied to keep an explainable history, and importing the same file again restores it.
    func delete(_ preset: PresetRecord) {
        cancelHover(reason: "delete")
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete the preset “\(preset.name)”?"
        alert.informativeText = "It is removed from the list in every catalog. Photos it was applied to keep their edits. Importing the same file again brings it back."
        let delete = alert.addButton(withTitle: "Delete")
        delete.setAccessibilityIdentifier("presets.delete.confirm")
        delete.hasDestructiveAction = true
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.setAccessibilityIdentifier("presets.delete.cancel")
        cancel.keyEquivalent = "\u{1b}"
        alert.window.setAccessibilityIdentifier("presets.deleteAlert")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            if let failure = await library.delete(preset.presetID) { show(failure, about: preset) }
        }
    }

    // MARK: Hover preview

    /// The pointer entered or left a row.
    func rowHover(_ preset: PresetRecord, inside: Bool) {
        perform(inside ? hover.enter(preset.presetID) : hover.leave(preset.presetID), preset: preset)
    }

    /// A row gained or lost keyboard focus.
    func rowFocus(_ preset: PresetRecord, focused: Bool) {
        perform(focused ? hover.focus(preset.presetID) : hover.leave(preset.presetID), preset: preset)
    }

    private func cancelHover(reason: String) {
        dwellTask?.cancel()
        if hover.cancel() == .restore { restore(reason: reason) }
    }

    private func previewEndedByDevelop() {
        dwellTask?.cancel()
        _ = hover.cancel()
        previewedPresetID = nil
    }

    private func restore(reason: String) {
        previewedPresetID = nil
        develop.endPresetPreview(reason: reason, notify: false)
    }

    private func perform(_ effect: PresetHoverPreview.Effect, preset: PresetRecord) {
        switch effect {
        case .none:
            break
        case .schedule(let token):
            dwellTask?.cancel()
            // The dwell replaces a preview that is already shown only when it elapses.
            dwellTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(Int(PresetHoverPreview.dwell * 1000)))
                guard let self, !Task.isCancelled else { return }
                self.perform(self.hover.dwellElapsed(token: token), preset: preset)
            }
        case .restore:
            dwellTask?.cancel()
            restore(reason: "leave")
        case .show(let presetID):
            showPreview(of: preset, presetID: presetID)
        }
    }

    private func showPreview(of preset: PresetRecord, presetID: PresetID) {
        guard workspaces.active == .develop, develop.activeVariant != nil, develop.presetBlockedReason == nil else {
            _ = hover.cancel()
            return
        }
        hoverSerial += 1
        let serial = hoverSerial
        let variant = develop.activeVariant
        let destination = develop.presetDestination
        Task {
            let result = await library.report(for: preset, destination: destination)
            // Stale: the pointer left, another row took over, or the photo changed meanwhile.
            guard serial == hoverSerial, hover.shown == presetID, develop.activeVariant == variant else { return }
            guard case .success(let report) = result, report.applyBlockedReason == nil, !report.delta.isEmpty else {
                // Nothing this build can show for this preset: no frame changes (the row says why).
                if hover.cancel() == .restore { restore(reason: "nothingToPreview") }
                return
            }
            let suffix = report.outcome.allowsFullApply ? "" : " (supported settings only)"
            if develop.beginPresetPreview(report.delta, banner: "Preview: \(preset.name) — not applied" + suffix) {
                previewedPresetID = presetID
                ledger?.record("presetHover", ["preset": presetID.description, "outcome": report.outcome.rawValue,
                                               "applicable": report.applicableCount])
            } else {
                _ = hover.cancel()
            }
        }
    }
}
