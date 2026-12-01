import Foundation
import Testing
@testable import PhotoDomain

/// INT-2 (orchestrator decisions 2026-10-03, rehearsal items 8 and 9): `develop.applyPreset` is a
/// Develop edit kind like every other single-photo edit, and the Library turns and flips are
/// develop *batch* kinds. Nothing may classify a command kind by its `develop.` prefix.
@Suite("INT-2 domain: Develop edit kinds and the Library turn batch kinds")
struct INT2DomainTests {
    static let asset = AssetID()

    static func application(name: String = "TV Warm", hundredths: Int = 45) throws -> PresetApplication {
        PresetApplication(
            presetID: PresetID(), versionID: PresetVersionID(), sourceHash: try SHA256Digest(bytes: [UInt8](repeating: 0xAB, count: 32)),
            capabilityHash: try SHA256Digest(bytes: [UInt8](repeating: 0xCD, count: 32)), tableVersion: "crs-fields/1", mode: .full, name: name,
            appliedRowIDs: ["FT-037"], delta: PresetRecipeDelta(exposure: .clamping(hundredths: hundredths))
        )
    }

    /// One patch of every `EditPatch` case (the switch makes a new case fail to compile here until
    /// it is listed, so the developEdits check below always covers every edit).
    static func everyPatch() throws -> [EditPatch] {
        let crop = try CropValues(left: 100_000, top: 0, right: 1_000_000, bottom: 1_000_000, angleHundredths: 0, aspect: .free, dihedral: .turns(0))
        let source = GeometrySourceSize(width: 6000, height: 4000)
        let patches: [EditPatch] = [
            .setExposure(.clamping(hundredths: 30)),
            .setTone(.contrast, 10),
            .applyAutoTone(.clamping(hundredths: 20), .identity),
            .setWhiteBalance(.clamping(temperature: 5200, tint: 4), .temperature),
            .setSharpen(.amount, 50),
            .setNoiseReduction(.luminance, 20),
            .setDetailBand(.clarity, 15),
            // ADR-130: Dehaze (`edit.dehaze`).
            .setDehaze(-20),
            .setPresence(.vibrance, 12),
            .setMixer(.saturation, .orange, -20),
            .resetMixer(.hue),
            .setTreatment(.grayscale),
            .applyTargeted(TargetedMixerChange(field: .luminance, dominant: .blue, values: [MixerBandValue(band: .blue, value: 10)])),
            .setToneCurve(.master, [CurveKnot(x: 0, y: 0), CurveKnot(x: 128, y: 140), CurveKnot(x: 255, y: 255)]),
            .setParametric(.lights, 20),
            .applyTargetedCurve([CurveKnot(x: 0, y: 0), CurveKnot(x: 100, y: 110), CurveKnot(x: 255, y: 255)]),
            .setGrade(.balance, 10),
            .setVignette(.amount, -20),
            .setGrain(.amount, 25, seed: 7),
            .setCrop(crop, .crop),
            .rotateQuarter(1),
            .flip(.horizontal),
            .resetCrop,
            .setPerspective(.vertical, 10, source: source),
            .resetPerspective(source: source),
            .applyPreset(try application()),
            // Batch B1-H: S17b's Lens Corrections edit (`edit.lens`).
            .lens(.setEnabled(true, source: source)),
            // Batch B1-J: S18b's Profile menu (`edit.cameraLook`). S17d's Defringe rows are `.lens` patches.
            .setCameraLook(CameraLookSelection(values: .identity, displayName: CameraLookText.nativeName)),
        ]
        for patch in patches {
            // Exhaustiveness guard: a new EditPatch case must be added to the list above.
            switch patch {
            case .setExposure, .setTone, .applyAutoTone, .setWhiteBalance, .setSharpen, .setNoiseReduction, .setDetailBand, .setDehaze, .setPresence,
                 .setMixer, .resetMixer, .setTreatment, .applyTargeted, .setToneCurve, .setParametric, .applyTargetedCurve, .setGrade,
                 .setVignette, .setGrain, .setCrop, .rotateQuarter, .flip, .resetCrop, .setPerspective, .resetPerspective, .applyPreset,
                 .lens, .setCameraLook:
                break
            }
        }
        return patches
    }

    @Test("develop.applyPreset is a Develop edit kind: developEdits is exactly the set of every patch's command kind, and holds no batch kind")
    func applyPresetIsADevelopEdit() throws {
        let kinds = Set(try Self.everyPatch().map(\.commandKind))
        #expect(kinds == EditCommandKind.developEdits, "every patch kind is a Develop edit, and every Develop edit kind has a patch")
        #expect(EditCommandKind.developEdits.contains(EditCommandKind.applyPreset))
        #expect(EditCommandKind.developEdits.isSubset(of: EditCommandKind.all))
        #expect(EditCommandKind.developEdits.isDisjoint(with: EditCommandKind.developBatchKinds),
                "a preset application is one photo's edit, never a develop batch (its prefix says nothing)")
        #expect(DevelopBatchKind(rawValue: EditCommandKind.applyPreset) == nil)
    }

    @Test("A preset application's history step is named after the preset and is undone like any other edit step")
    func applyPresetLabels() throws {
        let patch = EditPatch.applyPreset(try Self.application(name: "TV Warm"))
        #expect(patch.historyLabel == "Preset: TV Warm")
        #expect(HistoryLabels.undo(patch.historyLabel) == "Undo Preset: TV Warm" && HistoryLabels.redo(patch.historyLabel) == "Redo Preset: TV Warm")
        #expect(HistoryLabels.recovered(patch.historyLabel) == "Recovered Preset: TV Warm (not saved before quit)")
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: Self.asset), exposure: .zero)
        #expect(patch.applied(to: base).exposure.hundredths == 45 && patch.exposure?.hundredths == 45)
    }

    // MARK: Rendered files: RAW-only rows (rehearsal item 3)

    static func inspection(provider: String, controls: [ProviderControl]) -> RawInspection {
        RawInspection(
            providerID: provider, supportedDecoderVersions: ["1"], defaultDecoderVersion: "1", nativeWidth: 64, nativeHeight: 32,
            providerOrientation: 1, cameraModelListed: nil, controls: controls,
            lensCorrection: LensCorrectionState(supported: false, enabled: false), decodability: .decodable
        )
    }

    /// The controls the rendered-file provider reports (RenderedInspectionRule.configurationControls): no kelvin, no noise.
    static let renderedControls = [
        ProviderControl(name: "renderedAssumedSRGB", supported: true, value: 0), ProviderControl(name: "renderedBitsPerComponent", supported: true, value: 8),
        ProviderControl(name: "renderedGainMapIgnored", supported: true, value: 0), ProviderControl(name: "renderedImageIndex", supported: true, value: 0),
    ]

    @Test("A rendered file: white balance (kelvin) and provider noise reduction are unavailable by the provider's own answer, with the reason 'Not available for JPEG/HEIC/TIFF/PNG files'")
    func renderedRowsUnavailable() throws {
        #expect(RenderedProviderIdentity.rawOnlyRowReason == "Not available for JPEG/HEIC/TIFF/PNG files")
        let rendered = Self.inspection(provider: RenderedProviderIdentity.providerID, controls: Self.renderedControls)
        #expect(rendered.isRenderedSource)
        #expect(rendered.whiteBalanceSupport == .unsupported(reason: "Not available for JPEG/HEIC/TIFF/PNG files"))
        #expect(AsShotWhiteBalance(inspection: rendered) == nil && !rendered.supports(.neutralTemperature) && !rendered.supports(.neutralTint))
        for field in NoiseReductionField.allCases where field.isAvailable {
            #expect(rendered.noiseReductionSupport(field) == .unsupported(reason: "Not available for JPEG/HEIC/TIFF/PNG files"), "\(field)")
        }
        // The capability decides, not the provider's name: a RAW provider without the controls keeps the RAW wording,
        // and a rendered-provider inspection that did report the controls would offer them.
        let bare = Self.inspection(provider: "apple.cirawfilter", controls: [])
        #expect(bare.whiteBalanceSupport == .unsupported(reason: WhiteBalanceSupport.notRawReason))
        #expect(bare.noiseReductionSupport(.color) == .unsupported(reason: NoiseReductionSupport.notRawReason))
        let reporting = Self.inspection(provider: RenderedProviderIdentity.providerID, controls: Self.renderedControls + [
            ProviderControl(name: "neutralTemperature", supported: true, value: 5000), ProviderControl(name: "neutralTint", supported: true, value: 0),
            ProviderControl(name: "colorNoiseReductionAmount", supported: true, value: 0.5),
        ])
        #expect(reporting.whiteBalanceSupport == .supported && reporting.noiseReductionSupport(.color) == .supported)
    }

    @Test("A recipe that carries white balance or noise reduction for a rendered file stays refused, with the honest message")
    func renderedOverridesRefused() throws {
        let rendered = Self.inspection(provider: RenderedProviderIdentity.providerID, controls: Self.renderedControls)
        let base = DecodeConfig(sourceHash: try SHA256Digest(bytes: [UInt8](repeating: 7, count: 32)), inspection: rendered,
                                decoderSelection: "providerDefault", osRawIdentity: "27A1", orientation: 1)
        let carried = [
            DevelopValues(whiteBalance: .clamping(temperature: 5300, tint: 10)).providerOverrides,
            DevelopValues(noiseReduction: NoiseReductionValues.defaults.with(.color, 60)).providerOverrides,
        ]
        for overrides in carried {
            #expect(!overrides.isEmpty && !rendered.supports(overrides))
            do {
                _ = try base.applying(overrides)
                Issue.record("a RAW-only override was applied to a rendered file: \(overrides)")
            } catch {
                #expect(error.code == .unsupportedOperation && error.retryability == .permanent)
                #expect(error.safeDiagnostic.hasPrefix(DecodeConfig.overrideUnsupportedDiagnostic))
                // Batch B1-G: the row's wording holds "/", which PhotoError's sanitizer turns into <path>; the diagnostic uses
                // the same reason without it.
                #expect(error.safeDiagnostic.hasSuffix("(Not available for JPEG, HEIC, TIFF or PNG files)"), "\(error.safeDiagnostic)")
                #expect(!error.safeDiagnostic.contains("<path>"))
            }
        }
        // As Shot and default noise reduction carry no override: a rendered file renders them.
        #expect(DevelopValues().providerOverrides.isEmpty && (try? base.applying(.none)) == base)
    }

    @Test("Library turn batch kinds: relative, not streamed, S16's labels, and every one a known command kind")
    func turnKinds() {
        let relative = DevelopBatchKind.allCases.filter(\.isRelative)
        #expect(relative.map(\.rawValue) == ["develop.rotateLeft", "develop.rotateRight", "develop.flipHorizontal", "develop.flipVertical"])
        #expect(relative.map { $0.relativeStep } == [.rotateLeft, .rotateRight, .flipHorizontal, .flipVertical])
        // Batch B1-H: S22b's Reset to Defaults and S17b's lens defaults, lens update and import defaults are absolute too.
        // Batch B1-J: S18b's Apply Camera Default to Selected (`cameraDefaults`) is absolute.
        #expect(DevelopBatchKind.allCases.filter { !$0.isRelative }
            == [.paste, .pastePrevious, .sync, .reset, .resetToDefaults, .autoTone, .lensDefaults, .lensUpdate, .importDefaults, .cameraDefaults, .updateProcess])
        #expect(relative.allSatisfy { !$0.isStreamed && EditCommandKind.all.contains($0.rawValue) && EditCommandKind.developBatchKinds.contains($0.rawValue) })
        for kind in relative {
            let step = kind.relativeStep?.label ?? "?"
            #expect(kind.eventLabel(count: 1, allItems: false) == step)
            #expect(kind.eventLabel(count: 3, allItems: true) == "\(step) (batch of 3)")
            #expect(kind.batchLabel(count: 3, allItems: false) == "\(step) (3 Photos)")
        }
        #expect(DevelopBatchKind.rotateRight.progressVerb == "Rotating" && DevelopBatchKind.flipHorizontal.reportName == "Flip")
    }
}
