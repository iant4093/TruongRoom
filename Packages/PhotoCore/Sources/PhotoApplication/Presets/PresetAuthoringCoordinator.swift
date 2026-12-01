import Foundation
import Observation
import PhotoContracts
import PhotoDomain

/// The main-actor state of New Preset… (⌘⇧N in Develop), Update with Current Settings and
/// Export Preset… (S22c; S22 brief section 10; documents 12 and 32; ADR-059).
///
/// - **New Preset / Update** freeze the active photo's head recipe when the dialog opens, show the
///   settings checklist (``PresetSettingsChecklistSource``: S20a's settings-group registry at
///   integration, ``CurrentBuildPresetChecklist`` until then) and store exactly the checked
///   settings as a `native` version in the shared library. Nothing is stored until the library
///   call returned; a failure leaves the library unchanged and the dialog open with the reason.
/// - **Export** asks the library for Lightroom-format bytes. When settings would be left out,
///   the default export is refused with the list; "Export Supported Settings Only" is a second,
///   explicit request. Saving the bytes to a file the user chose is the window's job (a save
///   panel); nothing here touches the file system.
///
/// Registry changes are not on the Library undo list (C22-6, as S22a's rename and delete).
@MainActor
@Observable
public final class PresetAuthoringCoordinator {
    public enum Mode: Sendable, Hashable {
        case create
        case update(PresetRecord)
    }

    /// The open dialog's mode; nil when no dialog is open.
    public private(set) var mode: Mode?
    public var name = ""
    public var group = ""
    /// Checked checklist row IDs.
    public var checked: Set<String> = []
    public private(set) var isCommitting = false
    /// Why the last commit failed (nothing was stored), shown in the dialog.
    public private(set) var draftError: String?
    /// The recipe the dialog was opened on (the photo's head recipe at that moment).
    public private(set) var recipe: DevelopRecipe?

    public let items: [PresetChecklistItem]

    @ObservationIgnored private let service: any PresetAuthoringService
    @ObservationIgnored private let library: PresetImportCoordinator
    @ObservationIgnored private let checklist: any PresetSettingsChecklistSource

    public init(service: any PresetAuthoringService, library: PresetImportCoordinator, checklist: any PresetSettingsChecklistSource) {
        self.service = service
        self.library = library
        self.checklist = checklist
        items = checklist.items
    }

    /// "Exposure": what an export can write in this build (the dialogs say so).
    public var exportableSettingTitles: [String] { service.exportableSettingTitles }

    /// "Exposure": what a preset can hold in this build (the checklist's rows).
    public var storableSettingTitles: [String] { items.map(\.title) }

    /// INT-3: the checklist rows an exported Lightroom-format file cannot contain (a row is listed
    /// when any of its settings has no export encoder or supported mapping: the Transform today).
    /// A registry field with no preset field at all is metadata a preset never carries (batch B1-H:
    /// the lens profile assignment, ADR-031), so an export cannot lose it: it is skipped, as
    /// ``CurrentBuildPresetChecklist`` skips it when it builds the preset.
    public var unexportableItemTitles: [String] {
        let exportable = Set(exportableSettingTitles)
        return items.filter { item in
            item.fieldPaths.contains { path in
                let parts = path.split(separator: ".", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { return true }
                let all = PresetFieldTable.fields(of: SettingsFieldPath(operationID: parts[0], paramKey: parts[1]))
                if all.isEmpty { return false }
                let fields = all.filter(\.storable)
                return fields.isEmpty || fields.contains { !exportable.contains($0.title) }
            }
        }.map(\.title)
    }

    // MARK: Dialog

    /// Why New Preset… cannot open now, or nil.
    public func newPresetBlockedReason(hasPhoto: Bool) -> String? {
        if let failure = library.loadFailure { return failure }
        if !library.isLoaded { return "The preset library is loading…" }
        if !hasPhoto { return "Open a photo to make a preset from its settings." }
        if items.isEmpty { return "This build has no setting a preset can hold." }
        return nil
    }

    /// Opens New Preset… on the photo's head recipe, with the checklist's default rows checked.
    public func beginNewPreset(recipe: DevelopRecipe, group: String = "") {
        self.recipe = recipe
        name = ""
        self.group = group
        checked = Set(items.filter(\.defaultChecked).map(\.id))
        draftError = nil
        mode = .create
    }

    /// Opens Update with Current Settings on a preset. The rows checked first are those whose
    /// operations the preset's current version holds (by its report); when none matches, the
    /// checklist's defaults.
    public func beginUpdate(_ preset: PresetRecord, recipe: DevelopRecipe) async {
        var initial = Set(items.filter(\.defaultChecked).map(\.id))
        if case .success(let report) = await library.report(for: preset, destination: nil) {
            let operations = Set(report.fields.filter { $0.outcome == .supported || $0.outcome == .deferred }.compactMap(\.operation))
            let matching = Set(items.filter { !$0.operations.isDisjoint(with: operations) }.map(\.id))
            if !matching.isEmpty { initial = matching }
        }
        self.recipe = recipe
        name = preset.name
        group = preset.group
        checked = initial
        draftError = nil
        mode = .update(preset)
    }

    public func cancel() {
        guard !isCommitting else { return }
        mode = nil
        recipe = nil
        draftError = nil
    }

    public func checkAll() { checked = Set(items.map(\.id)) }
    public func checkNone() { checked = [] }

    /// The settings the dialog would store.
    public var settings: PresetRecipeDelta? {
        recipe.map { checklist.settings(of: $0, checked: checked) }
    }

    /// Why Create/Update is disabled now, or nil.
    public var commitBlockedReason: String? {
        guard let mode else { return "No preset dialog is open" }
        if isCommitting { return "Saving the preset…" }
        if case .create = mode, name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Enter a name for the preset." }
        if settings?.isEmpty ?? true { return "Check at least one setting." }
        return nil
    }

    /// Stores the dialog's preset. Returns the result and closes the dialog on success; keeps it
    /// open with ``draftError`` on failure (nothing was stored).
    @discardableResult
    public func commit() async -> PresetAuthoringResult? {
        guard commitBlockedReason == nil, let mode, let settings else { return nil }
        isCommitting = true
        draftError = nil
        defer { isCommitting = false }
        do {
            let result: PresetAuthoringResult
            switch mode {
            case .create:
                result = try await service.createPreset(name: name, group: group, settings: settings)
            case .update(let preset):
                result = try await service.updatePreset(preset.presetID, settings: settings)
            }
            library.adopt(result.snapshot)
            self.mode = nil
            recipe = nil
            return result
        } catch {
            draftError = PresetImportCoordinator.message(for: error)
            return nil
        }
    }

    // MARK: Export

    /// The Lightroom-format bytes of a preset, or why not. Nothing is written to disk here.
    public func export(_ preset: PresetRecord, mode: PresetExportMode) async -> Result<PresetExportResult, PhotoError> {
        guard library.isLoaded, library.loadFailure == nil else {
            return .failure(PhotoError(.resourceUnavailable, safeDiagnostic: "the preset library is not loaded"))
        }
        do {
            return .success(try await service.exportPreset(preset.presetID, mode: mode))
        } catch {
            return .failure((error as? PhotoError) ?? PhotoError(.ioFailure, safeDiagnostic: "preset export failed"))
        }
    }
}

