import AppKit
import Foundation
import PhotoApplication
import PhotoContracts
import PhotoDomain

/// What the preset sheet is for.
struct ExportPresetSheetRequest: Identifiable {
    enum Kind: Equatable {
        case saveAs
        case rename(UUID)
    }

    let id = UUID()
    let kind: Kind
    let initialName: String
    let initialGroup: String
}

/// S21d: export presets (global files, ADR-052 item 3), the destination modes (Specific folder,
/// Same folder as original with a one-time write grant per folder, Choose folder later; an
/// optional subfolder), filename template v2 and the multi-preset fan-out (S21 brief 5.1–5.6).
///
/// - With no preset checked, the panel's settings are the single configuration. Checking presets
///   makes each one a configuration with its **own frozen copy** of settings, destination and
///   naming; the bottom bar shows "12 targets · 3 presets · 36 outputs · ≈1.4 GB est. · 2 issues"
///   before anything is queued.
/// - Clicking a preset's name loads it into the panel; Update with Current Settings writes the
///   panel back to it. A preset file that couldn't be read is listed with Reveal in Finder only.
/// - Destination mode, subfolder and naming are remembered per catalog, like the other settings.
extension ExportController {
    // MARK: Configurations

    /// The panel as one configuration.
    var panelConfig: ExportPlanConfig {
        ExportPlanConfig(preset: nil, settings: settings, destination: panelDestinationSpec, naming: naming,
                         folder: destinationMode == .specific ? destination : nil)
    }

    var panelDestinationSpec: ExportDestinationSpec {
        let subfolder = subfolderEnabled ? subfolderText.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespaces) : nil
        return ExportDestinationSpec(
            mode: destinationMode,
            folder: destinationMode == .specific ? destination.map { ExportFolderReference(bookmark: $0.bookmark, displayName: $0.displayName) } : nil,
            subfolder: subfolder
        )
    }

    var checkedPresetValues: [ExportPreset] {
        presetEntries.compactMap(\.preset).filter { checkedPresets.contains($0.id) }
    }

    /// The configurations of the next job: the checked presets in list order (their folders
    /// resolved to catalog roots), or the panel.
    func planConfigs() async -> [ExportPlanConfig] {
        let presets = checkedPresetValues
        guard !presets.isEmpty else { return [panelConfig] }
        var configs: [ExportPlanConfig] = []
        for preset in presets {
            var folder: ExportDestination?
            if preset.destination.mode == .specific, let reference = preset.destination.folder {
                folder = try? await coordinator.resolveFolder(reference)
            }
            configs.append(ExportPlanConfig(preset: ExportJobPresetReference(preset), settings: preset.settings,
                                            destination: preset.destination, naming: preset.naming, folder: folder))
        }
        return configs
    }

    /// `targets=12 configs=3 outputs=36 skipped=0 blocked=2 collisions=1 grants=1 identity=true` (the
    /// real-use tests read the planned counts from the bottom bar's value).
    var fanOutAccessibilityValue: String {
        "targets=\(fanOut.targetCount) configs=\(fanOut.configCount) outputs=\(fanOut.outputCount) skipped=\(fanOut.skippedCount) "
            + "blocked=\(fanOut.blockedOutputs.count) collisions=\(fanOut.crossConfigCollisions) grants=\(fanOut.grantsNeeded.count) "
            + "identity=\(fanOut.countIdentityHolds)"
    }

    var summaryBarText: String {
        if fanOut.configs.isEmpty { return report.rows.isEmpty ? "0 targets · 0 outputs" : report.summaryText }
        return fanOut.summaryText
    }

    func recordFanOut(_ fanOut: ExportFanOutReport) {
        ledger?.record("exportFanOut", [
            "value": fanOutAccessibilityValue,
            "names": fanOut.outputs.map { "\($0.itemIndex)=\($0.predictedName ?? "-"):\($0.status.word)" }.joined(separator: ","),
        ])
    }

    // MARK: Presets

    func reloadPresets() {
        guard let library = presetLibrary else { return }
        Task { @MainActor in
            do {
                let entries = try await library.reload()
                presetEntries = entries
                let ids = Set(entries.compactMap(\.preset).map(\.id))
                checkedPresets = checkedPresets.filter(ids.contains)
                if let loaded = loadedPresetID, !ids.contains(loaded) { loadedPresetID = nil }
                ledger?.record("exportPresets", [
                    "count": entries.count, "readable": ids.count,
                    "names": entries.map { $0.preset?.name ?? ("unreadable:" + $0.fileName) }.joined(separator: "|"),
                ])
                schedulePreflight()
            } catch {
                presetMessage = "Presets couldn't be read: " + ((error as? PhotoError)?.safeDiagnostic ?? "unknown error")
            }
        }
    }

    func isChecked(_ id: UUID) -> Bool { checkedPresets.contains(id) }

    func setChecked(_ id: UUID, _ checked: Bool) {
        if checked {
            guard !checkedPresets.contains(id) else { return }
            guard checkedPresets.count < ExportLimits.maximumConfigsPerJob else {
                presetMessage = "At most \(ExportLimits.maximumConfigsPerJob) presets can be exported at once."
                return
            }
            // Keep list order (the configuration order of the job).
            let order = presetEntries.compactMap(\.preset).map(\.id)
            checkedPresets = order.filter { $0 == id || checkedPresets.contains($0) }
        } else {
            checkedPresets.removeAll { $0 == id }
        }
        ledger?.record("exportPresetChecked", ["checked": checkedPresets.count])
        schedulePreflight()
    }

    /// Clicking a preset's name: its settings, destination and naming fill the panel.
    func loadPreset(_ preset: ExportPreset) {
        loadedPresetID = preset.id
        var next = preset.settings
        if formatUnavailableReason(next.format) != nil { next = .jpegDefault }
        apply(next.normalized())
        sizeFields = ExportSizeFields(settings.resize)
        destinationMode = preset.destination.mode
        subfolderEnabled = preset.destination.subfolder != nil
        subfolderText = preset.destination.subfolder ?? ""
        setNaming(preset.naming)
        if preset.destination.mode == .specific, preset.destination.folder == nil {
            // A specific-folder preset saved before a folder was chosen: the panel's old folder is
            // not carried into it (a later Update would otherwise write that folder into the preset).
            destination = nil
            destinationFacts = nil
        }
        if preset.destination.mode == .specific, let reference = preset.destination.folder {
            Task { @MainActor in
                do {
                    destination = try await coordinator.resolveFolder(reference)
                    destinationFacts = nil
                } catch {
                    presetMessage = "This preset's folder is unavailable; choose it again."
                }
                storeOutputPreferences()
                storePreferences()
                schedulePreflight()
            }
        }
        storeOutputPreferences()
        ledger?.record("exportPresetLoaded", ["preset": preset.id.uuidString.lowercased()])
        schedulePreflight()
    }

    func beginSaveAs() {
        presetSheet = ExportPresetSheetRequest(kind: .saveAs, initialName: "", initialGroup: "")
    }

    func beginRename(_ preset: ExportPreset) {
        presetSheet = ExportPresetSheetRequest(kind: .rename(preset.id), initialName: preset.name, initialGroup: preset.group ?? "")
    }

    /// The sheet's Save: a new preset (Save as Preset…) or a rename.
    func finishPresetSheet(name: String, group: String) {
        guard let request = presetSheet, let library = presetLibrary else { return }
        presetSheet = nil
        let destination = panelDestinationSpec
        let naming = self.naming
        let settings = self.settings
        Task { @MainActor in
            do {
                switch request.kind {
                case .saveAs:
                    let preset = try await library.saveNew(name: name, group: group, settings: settings, destination: destination, naming: naming)
                    loadedPresetID = preset.id
                    presetMessage = "Saved preset “\(preset.name)”."
                    ledger?.record("exportPresetSaved", ["preset": preset.id.uuidString.lowercased(), "file": preset.fileName])
                case .rename(let id):
                    let preset = try await library.rename(id: id, to: name)
                    presetMessage = "Renamed to “\(preset.name)”."
                    ledger?.record("exportPresetRenamed", ["preset": id.uuidString.lowercased()])
                }
            } catch {
                presetMessage = (error as? PhotoError)?.safeDiagnostic ?? "The preset could not be saved."
                ledger?.record("exportPresetFailed", ["code": (error as? PhotoError)?.code.rawValue ?? "unknown"])
            }
            presetEntries = await library.currentEntries
            schedulePreflight()
        }
    }

    func updatePreset(_ preset: ExportPreset) {
        guard let library = presetLibrary else { return }
        let destination = panelDestinationSpec
        let naming = self.naming
        let settings = self.settings
        Task { @MainActor in
            do {
                _ = try await library.update(id: preset.id, settings: settings, destination: destination, naming: naming)
                presetMessage = "Updated “\(preset.name)” with the current settings."
                ledger?.record("exportPresetUpdated", ["preset": preset.id.uuidString.lowercased()])
            } catch {
                presetMessage = (error as? PhotoError)?.safeDiagnostic ?? "The preset could not be updated."
                ledger?.record("exportPresetFailed", ["code": (error as? PhotoError)?.code.rawValue ?? "unknown"])
            }
            presetEntries = await library.currentEntries
            schedulePreflight()
        }
    }

    func duplicatePreset(_ preset: ExportPreset) {
        guard let library = presetLibrary else { return }
        Task { @MainActor in
            do {
                let copy = try await library.duplicate(id: preset.id)
                ledger?.record("exportPresetDuplicated", ["preset": copy.id.uuidString.lowercased()])
            } catch {
                presetMessage = (error as? PhotoError)?.safeDiagnostic ?? "The preset could not be duplicated."
            }
            presetEntries = await library.currentEntries
        }
    }

    /// Delete… asks first (the presetDeletion confirmation); queued jobs keep their frozen copy.
    func confirmDeletePreset() {
        guard let entry = presetDeletion, let preset = entry.preset, let library = presetLibrary else {
            presetDeletion = nil
            return
        }
        presetDeletion = nil
        Task { @MainActor in
            do {
                try await library.delete(id: preset.id)
                checkedPresets.removeAll { $0 == preset.id }
                if loadedPresetID == preset.id { loadedPresetID = nil }
                presetMessage = "Deleted “\(preset.name)”. Exports already queued with it are unchanged."
                ledger?.record("exportPresetDeleted", ["preset": preset.id.uuidString.lowercased()])
            } catch {
                presetMessage = (error as? PhotoError)?.safeDiagnostic ?? "The preset could not be deleted."
            }
            presetEntries = await library.currentEntries
            schedulePreflight()
        }
    }

    func revealPreset(_ entry: ExportPresetEntry) {
        guard let library = presetLibrary else { return }
        let url = library.fileURL(fileName: entry.fileName)
        ledger?.record("exportPresetReveal", ["file": entry.fileName])
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// `name=Web 2048 group=none checked=true loaded=false state=preset` /
    /// `name=<file> state=unreadable reason=needs a newer TruongRoom`.
    func accessibilityValue(_ entry: ExportPresetEntry) -> String {
        switch entry {
        case .preset(let preset, _):
            return "name=\(preset.name) group=\(preset.group ?? "none") checked=\(isChecked(preset.id)) "
                + "loaded=\(loadedPresetID == preset.id) state=preset file=\(preset.fileName)"
        case .unreadable(let fileName, let reason, let newer):
            return "name=\(fileName) state=unreadable newer=\(newer) reason=\(reason)"
        }
    }

    // MARK: Destination

    func setDestinationMode(_ mode: ExportDestinationMode) {
        guard mode != destinationMode else { return }
        destinationMode = mode
        storeOutputPreferences()
        ledger?.record("exportDestinationMode", ["mode": mode.rawValue])
        schedulePreflight()
        if mode == .sameAsOriginal { refreshGrantRows() }
    }

    func setSubfolderEnabled(_ enabled: Bool) {
        subfolderEnabled = enabled
        storeOutputPreferences()
        schedulePreflight()
    }

    func setSubfolderText(_ text: String) {
        subfolderText = text
        storeOutputPreferences()
        schedulePreflight()
    }

    /// Why the subfolder field's text is refused, or nil.
    var subfolderProblem: String? {
        guard subfolderEnabled else { return nil }
        if case .failure(let problem) = ExportDestinationSpec.validatedSubfolder(subfolderText) { return problem.message }
        return nil
    }

    /// "Same folder as original": Grant… opens a panel pre-pointed at the original's folder; the
    /// user clicks Grant, and only that exact folder is accepted (S21 brief 5.4; C21-4).
    func grant(_ request: ExportFanOutReport.GrantRequest) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Grant"
        panel.message = "Allow TruongRoom to save exported photos into “\(request.displayName)”. Choose that folder and click Grant."
        panel.identifier = NSUserInterfaceItemIdentifier("export.grantPanel")
        let sourceRoot = request.sourceRootID
        // The panel's handler holds the controller weakly; so does this task (an outer strong capture
        // would make the inner weak one meaningless).
        Task { @MainActor [weak self] in
            guard let self else { return }
            UITestPanels.prepare(panel, start: await coordinator.sourceRootURL(sourceRoot))
            let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
                guard let self else { return }
                guard response == .OK, let url = panel.url, UITestPanels.accepts(url) else {
                    self.ledger?.record("exportGrant", ["granted": false, "reason": "cancelled"])
                    return
                }
                Task { @MainActor in
                    do {
                        _ = try await self.coordinator.grantSourceFolder(sourceRoot, chosen: url)
                        self.presetMessage = "TruongRoom can now save into “\(request.displayName)”."
                        self.ledger?.record("exportGrant", ["granted": true, "sourceRoot": sourceRoot.description])
                    } catch {
                        self.presetMessage = (error as? PhotoError)?.safeDiagnostic ?? "The permission was not granted."
                        self.ledger?.record("exportGrant", ["granted": false, "code": (error as? PhotoError)?.code.rawValue ?? "unknown"])
                    }
                    self.refreshGrantRows()
                    self.schedulePreflight()
                }
            }
            if let window {
                panel.beginSheetModal(for: window, completionHandler: handle)
            } else {
                handle(panel.runModal())
            }
        }
    }

    /// Folder Permissions… lists active grants only (orchestrator 2026-11-08): a folder the user revoked disappears from
    /// the sheet. The revoked record stays in the catalog (queued items keep referencing it and fail honestly until the
    /// folder is granted again).
    func refreshGrantRows() {
        Task { @MainActor in
            grantRows = await coordinator.sourceFolderGrants().filter { !$0.revoked }
        }
    }

    func revokeGrant(_ row: SourceFolderGrantRow) {
        // Diagnostics only (lease 12, orchestrator 2026-11-08, INDEX 167): S21d RU-9's real Revoke click left no trace.
        // Requested (with the export state at that moment), completed (the store write returned) or failed (the error).
        ledger?.record("exportRevokeRequested", [
            "sourceRoot": row.sourceRootID.description, "jobRunning": runningJob != nil, "jobActive": hasActiveJob,
            "preflightInFlight": preflightInFlight,
        ])
        Task { @MainActor in
            do {
                _ = try await coordinator.revokeSourceFolderGrant(row.sourceRootID)
                ledger?.record("exportRevokeCompleted", ["sourceRoot": row.sourceRootID.description])
                presetMessage = "TruongRoom no longer saves into “\(row.sourceName)”."
                ledger?.record("exportRevoke", ["sourceRoot": row.sourceRootID.description])
            } catch {
                ledger?.record("exportRevokeFailed", [
                    "sourceRoot": row.sourceRootID.description,
                    "error": (error as? PhotoError)?.safeDiagnostic ?? String(describing: type(of: error)),
                ])
                presetMessage = (error as? PhotoError)?.safeDiagnostic ?? "The permission could not be revoked."
            }
            refreshGrantRows()
            schedulePreflight()
        }
    }

    /// "Choose folder later": one panel per such configuration at Queue Export.
    func chooseLaterFolder(for config: ExportPlanConfig) async -> ExportDestination? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Export Here"
        panel.message = "Choose the folder for “\(config.title)”."
        panel.identifier = NSUserInterfaceItemIdentifier("export.chooseLaterPanel")
        UITestPanels.prepare(panel)
        let response: NSApplication.ModalResponse
        if let window {
            response = await panel.beginSheetModal(for: window)
        } else {
            response = panel.runModal()
        }
        guard response == .OK, let url = panel.url, UITestPanels.accepts(url) else { return nil }
        do {
            let facts = try await coordinator.qualify(folder: url, catalogPackage: await sessionsPackageURL())
            if let refusal = facts.refusal {
                queueMessage = refusal
                return nil
            }
            let chosen = ExportDestination(rootID: OutputRootID(), bookmark: try makeBookmarkData(url), displayName: facts.displayName)
            await coordinator.register(chosen, url: url)
            return chosen
        } catch {
            queueMessage = (error as? PhotoError)?.safeDiagnostic ?? "This folder can't be used for export."
            return nil
        }
    }

    // MARK: Naming

    func setNaming(_ spec: ExportNamingSpec) {
        naming = spec
        templateText = spec.template.text
        templateProblem = nil
        startText = String(spec.start)
        storeOutputPreferences()
        schedulePreflight()
    }

    /// A built-in template from the menu.
    func chooseBuiltInTemplate(_ template: FilenameTemplate) {
        setNaming(ExportNamingSpec(template: template, custom: naming.custom, start: naming.start))
        ledger?.record("exportNamingTemplate", ["template": template.text])
    }

    /// The template text field: applied only when the strict parser accepts it; otherwise the
    /// reason is shown and Queue Export waits (the last valid template is never silently used).
    func setTemplateText(_ text: String) {
        templateText = text
        guard let codec = presetLibrary?.presetCodec else {
            templateProblem = "Custom templates are not available in this launch"
            return
        }
        do {
            let template = try codec.template(text, version: FilenameTemplate.exportVersion)
            templateProblem = nil
            naming = ExportNamingSpec(template: template, custom: naming.custom, start: naming.start)
            storeOutputPreferences()
            schedulePreflight()
        } catch {
            templateProblem = ((error as Any) as? PhotoError)?.safeDiagnostic ?? "This template is not valid."
        }
    }

    func setCustomText(_ text: String) {
        naming = ExportNamingSpec(template: naming.template, custom: text, start: naming.start)
        storeOutputPreferences()
        schedulePreflight()
    }

    func setStartText(_ text: String) {
        startText = text
        guard let value = Int(text.trimmingCharacters(in: .whitespaces)), (0...ExportNamingSpec.maximumStart).contains(value) else {
            templateProblem = "Start number must be 0…\(ExportNamingSpec.maximumStart)."
            return
        }
        if templateProblem?.hasPrefix("Start number") == true { templateProblem = nil }
        naming = ExportNamingSpec(template: naming.template, custom: naming.custom, start: value)
        storeOutputPreferences()
        schedulePreflight()
    }

    /// "IMG_0042.jpg" for the selected (or first) target under the panel's naming.
    var namingExample: String {
        let row = selectedRow.flatMap { self.row($0) } ?? report.rows.first
        let values = FilenameTemplate.Values(
            originalFileName: row?.fileName ?? "IMG_0042.CR3", captureTime: nil, camera: nil, custom: naming.custom, sequenceIndex: 0,
            sequenceStart: naming.start, total: max(report.targetCount, 1), presetName: nil, width: row?.outputWidth, height: row?.outputHeight
        )
        switch naming.template.stem(values) {
        case .success(let stem): return stem + "." + settings.format.fileExtension
        case .failure(let problem): return problem.message
        }
    }

    // MARK: Preferences (per catalog)

    func loadOutputPreferences() {
        destinationMode = .specific
        subfolderEnabled = false
        subfolderText = ""
        naming = .standard
        templateText = naming.template.text
        templateProblem = nil
        startText = "1"
        checkedPresets = []
        loadedPresetID = nil
        guard let modeKey = key("destinationMode") else { return }
        if let mode = preferenceString(modeKey).flatMap(ExportDestinationMode.init(rawValue:)) { destinationMode = mode }
        if let subfolder = preferenceString(key("subfolder")!), !subfolder.isEmpty {
            subfolderEnabled = true
            subfolderText = subfolder
        }
        if let text = preferenceString(key("namingTemplate")!), let codec = presetLibrary?.presetCodec,
           let template = try? codec.template(text, version: FilenameTemplate.exportVersion) {
            let start = Int(preferenceString(key("namingStart")!) ?? "1") ?? 1
            naming = ExportNamingSpec(template: template, custom: preferenceString(key("namingCustom")!), start: start)
            templateText = template.text
            startText = String(naming.start)
        }
    }

    func storeOutputPreferences() {
        guard let modeKey = key("destinationMode") else { return }
        setPreference(destinationMode.rawValue, modeKey)
        setPreference(subfolderEnabled ? subfolderText : "", key("subfolder")!)
        setPreference(naming.template.text, key("namingTemplate")!)
        setPreference(naming.custom ?? "", key("namingCustom")!)
        setPreference(String(naming.start), key("namingStart")!)
    }
}
