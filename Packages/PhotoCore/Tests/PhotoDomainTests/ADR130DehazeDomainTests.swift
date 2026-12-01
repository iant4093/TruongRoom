import Foundation
import Testing
@testable import PhotoDomain

/// ADR-130 domain half: `dehaze` v1 values and recipe element, the canonical order, the patch, command kind and label,
/// Copy/Paste/Sync, the preset field, the capability set and process-version isolation (ADR-100.1: a recipe without
/// Dehaze is exactly what it was; a recorded version is kept by every edit).
@Suite("ADR-130 Dehaze domain: values, encoding, order, patch, settings row, preset field, process version")
struct ADR130DehazeDomainTests {
    let asset = try! AssetID(string: "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0")
    var baseline: DevelopRecipe { DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero) }

    @Test("Values: −100…100 or invalidInput; version 1 only; identity is amount 0 at the current version; with(amount:) clamps and keeps the version")
    func values() throws {
        #expect(DehazeValues.identity.amount == 0 && DehazeValues.identity.version == 1 && DehazeValues.identity.isRecipeIdentity)
        let fresh = try DehazeValues()
        #expect(DehazeValues.identity.isRenderIdentity && fresh == .identity)
        #expect(caughtPhotoError { _ = try DehazeValues(amount: 101) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try DehazeValues(amount: -101) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try DehazeValues(amount: 10, version: 2) }?.code == .invalidInput, "a later version is never invented")
        let typical = try DehazeValues(amount: -16)
        #expect(typical.amount == -16 && typical.version == 1 && !typical.isRecipeIdentity && typical.strength == -0.16)
        #expect(typical.with(amount: 500).amount == 100 && typical.with(amount: -500).amount == -100 && typical.with(amount: 0) == .identity)
        #expect(DehazeValues.range == -100...100 && DehazeValues.keyboardStep == 5 && DehazeValues.fineStep == 1)
        #expect(DehazeValues.algorithmVersion == 1 && DehazeValues.renderableVersions == [1])
    }

    @Test("Element bytes: {\"id\":\"dehaze\",\"params\":{\"amount\":N},\"version\":1}; canonical order exposure → dehaze → detailBand → basicTone")
    func encodingAndOrder() throws {
        var values = DevelopValues.identity
        values.basicTone = try BasicToneValues(contrast: 12)
        values.detailBand = try DetailBandValues(texture: 11)
        values.dehaze = try DehazeValues(amount: 25)
        values.exposure = .clamping(hundredths: 37)
        let recipe = baseline.upgradedToCurrentGraph().with(values: values)
        #expect(recipe.operationKinds == [.exposure, .dehaze, .detailBand, .basicTone])
        #expect(recipe.values == values && recipe.disallowedOperationKinds.isEmpty)
        let text = String(decoding: try recipe.encoded(), as: UTF8.self)
        #expect(text.contains(#"{"id":"exposure","params":{"ev":0.37},"version":1},{"id":"dehaze","params":{"amount":25},"version":1},{"id":"detailBand""#))
        #expect(baseline.with(dehaze: values.dehaze).disallowedOperationKinds == [.dehaze], "graph 1 may not carry it")
        #expect(baseline.with(dehaze: .identity).operationKinds.isEmpty)
        #expect(GraphRegistry.entry(for: .dehaze).isAvailable && GraphRegistry.entry(for: .dehaze).slot == .dehaze)
    }

    @Test("Process version (ADR-100.1): a recipe without Dehaze is byte-identical to what it was; every edit keeps a recorded version")
    func processVersionIsolation() throws {
        // A recipe built without Dehaze carries no dehaze element and the same bytes as before the operator existed.
        let without = baseline.upgradedToCurrentGraph().with(exposure: .clamping(hundredths: 50)).with(detailBand: try DetailBandValues(clarity: 8))
        #expect(without.dehaze == .identity && !without.operationKinds.contains(.dehaze))
        let bytes = String(decoding: try without.encoded(), as: UTF8.self)
        #expect(!bytes.contains("dehaze"))
        #expect(bytes.contains(#""operations":[{"id":"exposure","params":{"ev":0.5},"version":1},{"id":"detailBand","params":{"clarity":8,"texture":0},"version":"#
            + "\(DetailBandValues.algorithmVersion)}]"))
        // Edits of other fields never add or change Dehaze; a Dehaze edit keeps the head's recorded version.
        let head = without.with(dehaze: try DehazeValues(amount: 20))
        #expect(EditPatch.setExposure(.clamping(hundredths: 10)).applied(to: without).dehaze == .identity)
        #expect(EditPatch.setDehaze(-30).applied(to: head).dehaze == (try DehazeValues(amount: -30, version: head.dehaze.version)))
        #expect(EditPatch.setDehaze(0).applied(to: head).operationKinds == [.exposure, .detailBand], "0 removes the operation")
        // The process-update command has no Dehaze step (version 1 is the only version): nothing pending for it.
        #expect(!CurrentProcess.pendingSteps(head).contains { $0.rawValue.lowercased().contains("dehaze") })
    }

    @Test("Patch: label \"Dehaze\", command kind edit.dehaze (a Develop edit), intent {\"setDehaze\":{\"value\":N}}, recovered label")
    func patch() throws {
        let patch = EditPatch.setDehaze(35)
        #expect(patch.historyLabel == "Dehaze" && patch.commandKind == "edit.dehaze" && EditCommandKind.dehaze == "edit.dehaze")
        #expect(EditCommandKind.all.contains("edit.dehaze") && EditCommandKind.developEdits.contains("edit.dehaze"))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        #expect(String(decoding: try encoder.encode(patch), as: UTF8.self) == #"{"setDehaze":{"value":35}}"#)
        let base = baseline.upgradedToCurrentGraph()
        #expect(HistoryLabels.gestureLabel(from: base, to: patch.applied(to: base)) == "Dehaze")
        #expect(HistoryLabels.gestureLabel(from: base, to: patch.applied(to: base).with(exposure: .clamping(hundredths: 5))) == "Edit")
    }

    @Test("Copy/Paste/Sync: one top-level Dehaze row, checked by default, that copies exactly the amount")
    func settingsRow() throws {
        let registry = SettingsRegistry.current
        #expect(registry.allItemIDs.contains(.dehaze) && registry.defaultItemIDs.contains(.dehaze) && registry.unavailableRows.isEmpty)
        #expect(registry.claimedRecipeProperties.contains("dehaze"))
        let source = baseline.upgradedToCurrentGraph().with(dehaze: try DehazeValues(amount: -40)).with(exposure: .clamping(hundredths: 80))
        let destination = baseline.upgradedToCurrentGraph().with(dehaze: try DehazeValues(amount: 10))
        guard case .merged(let merged, _) = SettingsMerge.merge(destination: destination, source: source, items: [.dehaze]) else {
            Issue.record("the Dehaze row did not merge")
            return
        }
        let copied = try DehazeValues(amount: -40)
        #expect(merged.dehaze == copied && merged.exposure == destination.exposure, "only the amount is copied")
        #expect(registry.values(of: source)[SettingsFieldPath(operationID: "dehaze", paramKey: "amount")] == .integer(-40))
    }

    @Test("Presets: a dehaze.amount field (−100…100, default 0) that keeps the recorded version; the capability set renders dehaze v1")
    func presetField() throws {
        let field = try #require(PresetFieldTable.field(PresetFieldTable.dehazePath))
        #expect(PresetFieldTable.dehazePath == "dehaze.amount" && field.operation == "dehaze" && field.version == 1 && field.title == "Dehaze")
        #expect(field.registryPath == SettingsFieldPath(operationID: "dehaze", paramKey: "amount"))
        var values = DevelopValues.identity
        values.dehaze = try DehazeValues(amount: 12)
        #expect(field.value(in: values) == .integer(12))
        #expect(DevelopCapabilitySet.renderedVersions["dehaze"] == 1 && DevelopCapabilitySet.current.renders("dehaze", version: 1))
    }
}
