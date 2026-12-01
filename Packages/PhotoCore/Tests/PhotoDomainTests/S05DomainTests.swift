import Foundation
import PhotoDomain
import Testing

/// S05 Domain values: the decoder pin (D4-2, C5-12), recipe artifacts, edit patches and
/// history labels.
@Suite("S05 domain values")
struct S05DomainTests {
    let asset = try! AssetID(string: "00112233-4455-6677-8899-aabbccddeeff")

    @Test("The baseline's providerConfig bytes are unchanged; a pin adds decoderVersion and providerID")
    func pinnedProviderConfig() throws {
        let baseline = String(decoding: try RecipeEncoder.encode(BaselineRecipe(sourceAssetID: asset)), as: UTF8.self)
        #expect(baseline.contains(#""providerConfig":{"decoderSelection":"providerDefault","kind":"cameraRaw"}"#))
        let pinned = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .clamping(hundredths: 37))
            .pinning(providerID: "apple.cirawfilter", decoderVersion: "9")
        let text = String(decoding: try pinned.encoded(), as: UTF8.self)
        #expect(text.contains(#""providerConfig":{"decoderSelection":"pinned","decoderVersion":"9","kind":"cameraRaw","providerID":"apple.cirawfilter"}"#))
        #expect(pinned.providerConfig.isPinned)
        let repinned = pinned.pinning(providerID: "other", decoderVersion: "10")
        #expect(repinned == pinned, "later edits keep the first pin")
        #expect(pinned.with(exposure: .zero).providerConfig.isPinned, "undo to the baseline restores its bytes, not a re-edit")
    }

    @Test("acceptedArtifacts encode {formatID, formatVersion, hash, role} with a lowercase hash")
    func artifactReferences() throws {
        let hash = try SHA256Digest(bytes: [UInt8](repeating: 0xAB, count: 32))
        let recipe = DevelopRecipe(
            sourceAssetID: asset, providerConfig: RecipeProviderConfig(), exposure: .zero,
            acceptedArtifacts: [AcceptedArtifactReference(hash: hash, role: "mask", formatID: "test.f32", formatVersion: 1)]
        )
        let text = String(decoding: try recipe.encoded(), as: UTF8.self)
        #expect(text.contains(#""acceptedArtifacts":[{"formatID":"test.f32","formatVersion":1,"hash":"\#(String(repeating: "ab", count: 32))","role":"mask"}]"#))
    }

    @Test("Edit patches: label, application and intent encoding; history actions")
    func patches() throws {
        let patch = EditPatch.setExposure(.clamping(hundredths: -150))
        #expect(patch.historyLabel == "Exposure")
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero)
        #expect(patch.applied(to: base).exposure.hundredths == -150)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        #expect(String(decoding: try encoder.encode(patch), as: UTF8.self) == #"{"setExposure":{"hundredths":-150}}"#)
        #expect(HistoryAction.edit.createsRevision && HistoryAction.recover.createsRevision && HistoryAction.snapshotApply.createsRevision)
        #expect(!HistoryAction.undo.createsRevision && !HistoryAction.redo.createsRevision && !HistoryAction.importBaseline.createsRevision)
        #expect(HistoryAction.snapshotApply.rawValue == "snapshot.apply" && HistoryAction.importBaseline.rawValue == "import")
        #expect(HistoryLabels.recovered("Exposure") == "Recovered Exposure (not saved before quit)")
        #expect(HistoryLabels.restoredKept("Exposure") == "Recovered Exposure (kept after a save failure)")
        #expect(HistoryLabels.undo("Exposure") == "Undo Exposure")
        #expect(EditCommandKind.all.contains("edit.exposure") && EditCommandKind.all.count == 50,
                "S05a adds metadata.set, batch.undo, batch.redo; S09 adds edit.tone and edit.autoTone; S08 adds edit.whiteBalance; S13 adds edit.detail and edit.noise; S14 adds edit.detailBand; S04b adds decoder.upgrade; S10 adds edit.presence, edit.mixer, edit.treatment; S11 adds edit.curve; S12 adds edit.grade; S15 adds edit.vignette, edit.grain; S16 adds edit.geometry; S20b adds edit.historyMove, its step, snapshot.rename and snapshot.update; S20a adds develop.paste, develop.pastePrevious, develop.sync, develop.reset and develop.autoTone; S22a adds develop.applyPreset; INT-2 adds S16's Library turns develop.rotateLeft, develop.rotateRight, develop.flipHorizontal and develop.flipVertical as develop batch kinds; S17b adds edit.lens, develop.lensDefaults and develop.lensUpdate; S22b adds develop.resetToDefaults; batch B1-H adds develop.importDefaults (ADR-083 item 3); S18b (batch B1-J) adds edit.cameraLook and develop.cameraDefaults; ADR-100.1 adds develop.updateProcess; ADR-130 adds edit.dehaze")
    }
}
