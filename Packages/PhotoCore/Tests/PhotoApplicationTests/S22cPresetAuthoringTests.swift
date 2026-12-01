import Foundation
import PhotoApplication
import PhotoContracts
import PhotoDomain
import Testing

/// A scripted ``PresetAuthoringService``.
final class FakeAuthoringService: PresetAuthoringService, @unchecked Sendable {
    private let lock = NSLock()
    let exportableSettingTitles = ["Exposure"]
    var createError: PhotoError?
    var exportResult: PresetExportResult?
    var snapshotToReturn = PresetLibrarySnapshot.empty
    private(set) var calls: [String] = []
    private(set) var settings: [PresetRecipeDelta] = []

    private func record(_ call: String, _ delta: PresetRecipeDelta? = nil) {
        lock.lock()
        calls.append(call)
        if let delta { settings.append(delta) }
        lock.unlock()
    }

    func createPreset(name: String, group: String, settings: PresetRecipeDelta) async throws -> PresetAuthoringResult {
        record("create \(name)|\(group)", settings)
        if let createError { throw createError }
        let preset = S22aSupport.preset(name, group: group)
        snapshotToReturn = PresetLibrarySnapshot(sequence: snapshotToReturn.sequence + 1, presets: snapshotToReturn.presets + [preset])
        return PresetAuthoringResult(snapshot: snapshotToReturn, presetID: preset.presetID, versionID: preset.currentVersionID)
    }

    func updatePreset(_ presetID: PresetID, settings: PresetRecipeDelta) async throws -> PresetAuthoringResult {
        record("update", settings)
        return PresetAuthoringResult(snapshot: snapshotToReturn, presetID: presetID, versionID: nil)
    }

    func exportPreset(_ presetID: PresetID, mode: PresetExportMode) async throws -> PresetExportResult {
        record("export \(mode.rawValue)")
        guard let exportResult else { throw PhotoError(.ioFailure, safeDiagnostic: "no export scripted") }
        return exportResult
    }
}

/// A checklist double standing in for S20a's settings-group registry: two groups, three rows,
/// one of them unchecked by default (as S20a's Crop).
struct ChecklistDouble: PresetSettingsChecklistSource {
    var items: [PresetChecklistItem] {
        [
            PresetChecklistItem(id: "basicTone.exposure", title: "Exposure", groupTitle: "Basic Tone", fieldPaths: ["exposure.ev"], defaultChecked: true),
            PresetChecklistItem(id: "basicTone.contrast", title: "Contrast", groupTitle: "Basic Tone", fieldPaths: ["basicTone.contrast"], defaultChecked: true),
            PresetChecklistItem(id: "crop.crop", title: "Crop", groupTitle: "Crop", fieldPaths: ["cropGeometry.rect"], defaultChecked: false),
        ]
    }

    func settings(of recipe: DevelopRecipe, checked: Set<String>) -> PresetRecipeDelta {
        PresetRecipeDelta(exposure: checked.contains("basicTone.exposure") ? recipe.exposure : nil)
    }
}

@Suite("S22c preset authoring coordinator", .serialized)
@MainActor
struct S22cPresetAuthoringTests {
    static func rig(loaded: Bool = true) async -> (PresetAuthoringCoordinator, FakeAuthoringService, FakePresetLibrary, PresetImportCoordinator) {
        let library = FakePresetLibrary()
        let importer = PresetImportCoordinator(service: library)
        if loaded { await importer.load() }
        let service = FakeAuthoringService()
        return (PresetAuthoringCoordinator(service: service, library: importer, checklist: ChecklistDouble()), service, library, importer)
    }

    @Test("The checklist comes from the source; New Preset checks its defaults and freezes the recipe it was opened on")
    func newPresetDefaults() async {
        let (coordinator, _, _, _) = await Self.rig()
        #expect(coordinator.items.map(\.id) == ["basicTone.exposure", "basicTone.contrast", "crop.crop"])
        #expect(coordinator.mode == nil && coordinator.commitBlockedReason != nil)
        coordinator.beginNewPreset(recipe: S22aSupport.recipe(37))
        #expect(coordinator.mode == .create && coordinator.checked == ["basicTone.exposure", "basicTone.contrast"])
        #expect(coordinator.commitBlockedReason == "Enter a name for the preset.")
        coordinator.name = "  "
        #expect(coordinator.commitBlockedReason == "Enter a name for the preset.")
        coordinator.name = "TV New"
        #expect(coordinator.commitBlockedReason == nil)
        #expect(coordinator.settings == PresetRecipeDelta(exposure: .clamping(hundredths: 37)))
        coordinator.checkNone()
        #expect(coordinator.commitBlockedReason == "Check at least one setting.")
        coordinator.checked = ["basicTone.contrast"]
        #expect(coordinator.commitBlockedReason == "Check at least one setting.", "a row with no value in this build stores nothing")
        coordinator.checkAll()
        #expect(coordinator.checked.count == 3)
        #expect(coordinator.storableSettingTitles == ["Exposure", "Contrast", "Crop"] && coordinator.exportableSettingTitles == ["Exposure"])
    }

    @Test("Create stores the checked settings of the frozen recipe, adopts the returned snapshot and closes the dialog")
    func create() async {
        let (coordinator, service, _, importer) = await Self.rig()
        coordinator.beginNewPreset(recipe: S22aSupport.recipe(-120), group: "TV Group")
        coordinator.name = "TV Created"
        let result = await coordinator.commit()
        #expect(result?.changed == true)
        #expect(service.calls == ["create TV Created|TV Group"])
        #expect(service.settings == [PresetRecipeDelta(exposure: .clamping(hundredths: -120))])
        #expect(coordinator.mode == nil && coordinator.recipe == nil && coordinator.draftError == nil)
        #expect(importer.snapshot.visible.map(\.name) == ["TV Created"], "the list shows the new preset")
    }

    @Test("A failed create keeps the dialog open with the reason; nothing else changes")
    func createFailure() async {
        let (coordinator, service, _, importer) = await Self.rig()
        service.createError = PhotoError(.invalidInput, safeDiagnostic: "a preset with this name is already in this group")
        coordinator.beginNewPreset(recipe: S22aSupport.recipe(10))
        coordinator.name = "TV Taken"
        #expect(await coordinator.commit() == nil)
        #expect(coordinator.mode == .create && coordinator.draftError?.contains("already in this group") == true)
        #expect(importer.snapshot.visible.isEmpty)
        coordinator.cancel()
        #expect(coordinator.mode == nil && coordinator.draftError == nil)
    }

    @Test("Update prefills the rows whose operations the preset's report holds; identical settings report unchanged")
    func update() async {
        let (coordinator, service, library, _) = await Self.rig()
        library.reportToReturn = S22aSupport.report(.fully, hundredths: 50)
        let preset = S22aSupport.preset("TV Existing")
        await coordinator.beginUpdate(preset, recipe: S22aSupport.recipe(50))
        #expect(coordinator.mode == .update(preset) && coordinator.name == "TV Existing")
        #expect(coordinator.checked == ["basicTone.exposure"], "the preset holds exposure only")
        #expect(coordinator.commitBlockedReason == nil)
        let result = await coordinator.commit()
        #expect(result?.changed == false && service.calls == ["update"])
        // Without a readable report the defaults are checked.
        library.reportToReturn = nil
        await coordinator.beginUpdate(preset, recipe: S22aSupport.recipe(0))
        #expect(coordinator.checked == ["basicTone.exposure", "basicTone.contrast"])
    }

    @Test("New Preset is unavailable before the library loads and without a photo, with the reason in words")
    func blockedReasons() async {
        let (unloaded, _, _, _) = await Self.rig(loaded: false)
        #expect(unloaded.newPresetBlockedReason(hasPhoto: true) == "The preset library is loading…")
        let (coordinator, _, _, _) = await Self.rig()
        #expect(coordinator.newPresetBlockedReason(hasPhoto: false) == "Open a photo to make a preset from its settings.")
        #expect(coordinator.newPresetBlockedReason(hasPhoto: true) == nil)
    }

    @Test("Export passes the mode through; a blocked result is returned as blocked, never saved")
    func export() async {
        let (coordinator, service, _, _) = await Self.rig()
        let preset = S22aSupport.preset("TV Export")
        let report = PresetExportReport(
            presetID: preset.presetID, mode: .full, verbatim: false, written: [],
            omitted: [PresetExportOmission(setting: "Future", path: "future.setting", reason: "a setting from a newer TruongRoom")], notes: []
        )
        service.exportResult = .blocked(report)
        guard case .success(.blocked(let blocked)) = await coordinator.export(preset, mode: .full) else {
            Issue.record("not blocked")
            return
        }
        #expect(blocked.blocksFullExport && blocked.headline == "Exported 0 settings · 1 setting left out")
        service.exportResult = .ready(bytes: Data("x".utf8), suggestedFileName: "TV Export.xmp", report: report)
        guard case .success(.ready(_, let name, _)) = await coordinator.export(preset, mode: .supportedOnly) else {
            Issue.record("not ready")
            return
        }
        #expect(name == "TV Export.xmp" && service.calls == ["export full", "export supportedOnly"])
        service.exportResult = nil
        guard case .failure = await coordinator.export(preset, mode: .full) else {
            Issue.record("a failure was not reported")
            return
        }
    }

    @Test("The current-build checklist is the S20a registry without Crop (INT-3), Exposure first in Basic Tone; a checked zero is a setting")
    func currentBuildChecklist() {
        let checklist = CurrentBuildPresetChecklist()
        // Batch B1-J: nor the Profile row (S18b; no native preset field until S18c).
        #expect(checklist.items.count == SettingsRegistry.current.items.count - 2 && !checklist.items.contains { $0.id == SettingsItemID.crop.rawValue }
            && !checklist.items.contains { $0.id == SettingsItemID.cameraProfile.rawValue })
        let exposure = checklist.items.first { $0.id == "basicTone.exposure" }
        #expect(exposure?.fieldPaths == ["exposure.ev"] && exposure?.operations == ["exposure"] && exposure?.groupTitle == "Basic Tone")
        #expect(checklist.items.first?.groupTitle == "Treatment & Profile", "Lightroom's checklist order")
        #expect(checklist.settings(of: S22aSupport.recipe(0), checked: ["basicTone.exposure"]) == PresetRecipeDelta(exposure: .zero))
        #expect(checklist.settings(of: S22aSupport.recipe(25), checked: []).isEmpty)
    }
}
