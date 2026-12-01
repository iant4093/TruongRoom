import Foundation
import PhotoDomain
import Testing

/// ADR-101: built-in (in-file) lens correction — the policy v1 matrix, the recorded value in the recipe and
/// in the decode configuration (hash changes only with the value), and the effective decoder state.
@Suite("ADR-101 embedded lens policy and recorded value")
struct ADR101EmbeddedLensTests {
    let asset = try! AssetID(string: "00112233-4455-6677-8899-aabbccddeeff")

    static func resolve(_ make: String?, _ model: String?, _ facts: EmbeddedLensFacts = EmbeddedLensFacts(), profile: String? = nil,
                        version: Int = EmbeddedLensPolicy.currentVersion) -> EmbeddedLensDecision {
        EmbeddedLensPolicy.resolve(EmbeddedLensPolicy.Input(make: make, model: model, facts: facts, lightroomLensProfileName: profile), version: version)
    }

    // MARK: Policy v1 matrix

    @Test("Sony E/FE interchangeable-lens ARW is off whatever the camera set (Off, Auto, Auto fixed by lens, no parameters)")
    func sonyInterchangeable() {
        for setting in [0, 1, 17, 255, nil] as [Int?] {
            for model in ["ILCE-6000", "ILCE-7CM2", "ZV-E10", "ILCE-7M3", "NEX-7", "ILME-FX3"] {
                let decision = Self.resolve("SONY", model, EmbeddedLensFacts(format: .tiff, sonyDistortionCorrection: setting))
                #expect(decision.rule == .sonyInterchangeable && !decision.enabled && decision.verified, "\(model) \(String(describing: setting))")
                #expect(decision.policy == 2)
            }
        }
        #expect(Self.resolve("SONY", "ILCE-6000", EmbeddedLensFacts(format: .tiff, sonyDistortionCorrection: 17)).note == "camera setting: Auto fixed by lens")
        // Sony compacts carry fixed-lens data: on.
        #expect(Self.resolve("SONY", "DSC-RX100M7", EmbeddedLensFacts(format: .tiff, sonyDistortionCorrection: 1)).rule == .fixedLensCompact)
        #expect(Self.resolve("SONY", "ZV-1", EmbeddedLensFacts(format: .tiff)).enabled)
    }

    @Test("Nikon Z (v2): the observed Z 50 on and Z6III off (both Optional); other bodies Required/Optional on (unverified); Off and no data off")
    func nikonZ() {
        func z(_ value: Int?, _ model: String = "NIKON Z 7", version: Int = EmbeddedLensPolicy.currentVersion) -> EmbeddedLensDecision {
            Self.resolve("NIKON CORPORATION", model, EmbeddedLensFacts(format: .tiff, nikonDistortionCorrection: value), version: version)
        }
        // Batch 3: both files carry "On (Optional)"; Lightroom applies built-in on the Z 50 and not on the Z6III.
        #expect(z(1, "NIKON Z 50").rule == .nikonZObservedBuiltIn && z(1, "NIKON Z 50").enabled && z(1, "NIKON Z 50").verified)
        #expect(z(1, "NIKON Z6_3").rule == .nikonZObservedNone && !z(1, "NIKON Z6_3").enabled && z(1, "NIKON Z6_3").verified)
        #expect(z(2, "NIKON Z 50").rule == .nikonZOff, "an observed body with its data switched off: off")
        #expect(z(3).rule == .nikonZRequired && z(3).enabled && !z(3).verified, "Required: on, no file observed")
        #expect(z(1).rule == .nikonZOptional && z(1).enabled && !z(1).verified, "Optional on an unobserved body: on, unverified")
        #expect(z(2).rule == .nikonZOff && !z(2).enabled)
        #expect(z(0).rule == .nikonZNoData && !z(0).enabled)
        #expect(z(nil).rule == .nikonZNoData)
        // v1 (kept for recipes it resolved): every Optional body on.
        #expect(z(1, "NIKON Z6_3", version: 1).rule == .nikonZOptional && z(1, "NIKON Z6_3", version: 1).enabled)
        #expect(z(1, "NIKON Z 50", version: 1).policy == 1)
        #expect(z(1, "NIKON D850").rule == .notCovered && !z(1, "NIKON D850").enabled, "a DSLR: Apple does not correct it; unchanged")
        #expect(Self.resolve("NIKON", "COOLPIX P1000").rule == .fixedLensCompact)
    }

    @Test("Fujifilm RAF: non-zero geometry on; zero or absent parameters off")
    func fujifilm() {
        #expect(Self.resolve("FUJIFILM", "X-H1", EmbeddedLensFacts(format: .raf, fujifilmGeometryNonZero: true)).rule == .fujifilmGeometry)
        #expect(Self.resolve("FUJIFILM", "X-H1", EmbeddedLensFacts(format: .raf, fujifilmGeometryNonZero: true)).enabled)
        let zero = Self.resolve("FUJIFILM", "X100F", EmbeddedLensFacts(format: .raf, fujifilmGeometryNonZero: false))
        #expect(zero.rule == .fujifilmNoGeometry && !zero.enabled, "the X100F's parameters are all zero")
        #expect(Self.resolve("FUJIFILM", "X-S10", EmbeddedLensFacts(format: .raf)).rule == .fujifilmNoGeometry)
    }

    @Test("Micro Four Thirds RW2/ORF on; Lumix S (full frame) not covered; compacts on")
    func microFourThirdsAndCompacts() {
        #expect(Self.resolve("Panasonic", "DMC-GX80", EmbeddedLensFacts(format: .rw2)).rule == .microFourThirds)
        #expect(Self.resolve("Panasonic", "DC-G9", EmbeddedLensFacts(format: .rw2)).enabled)
        #expect(Self.resolve("OLYMPUS CORPORATION", "E-M1MarkII", EmbeddedLensFacts(format: .orf)).rule == .microFourThirds)
        #expect(Self.resolve("OM Digital Solutions", "OM-1", EmbeddedLensFacts(format: .orf)).rule == .microFourThirds)
        #expect(Self.resolve("Panasonic", "DC-S5", EmbeddedLensFacts(format: .rw2)).rule == .notCovered)
        #expect(Self.resolve("Panasonic", "DMC-LX3", EmbeddedLensFacts(format: .rw2)).rule == .fixedLensCompact)
        #expect(Self.resolve("Canon", "Canon PowerShot G5 X Mark II", EmbeddedLensFacts(format: .isobmff)).rule == .fixedLensCompact)
    }

    @Test("Canon: the R7 is not covered (unchanged); the R5 Mark II off in v2 (Lightroom shows None), on in v1; other bodies off")
    func canon() {
        let r7 = Self.resolve("Canon", "Canon EOS R7", EmbeddedLensFacts(format: .isobmff))
        #expect(r7.rule == .notCovered && !r7.enabled && r7.verified)
        let r5 = Self.resolve("Canon", "Canon EOS R5m2", EmbeddedLensFacts(format: .isobmff))
        #expect(r5.rule == .canonEOSRObservedNone && !r5.enabled && r5.verified && r5.policy == 2)
        let r5v1 = Self.resolve("Canon", "Canon EOS R5m2", EmbeddedLensFacts(format: .isobmff), version: 1)
        #expect(r5v1.rule == .canonEOSRSupported && r5v1.enabled && !r5v1.verified && r5v1.policy == 1)
        for model in ["Canon EOS R6m2", "Canon EOS R10", "Canon EOS 7D Mark II", "Canon EOS 6D"] {
            #expect(Self.resolve("Canon", model).rule == .notCovered, "\(model)")
        }
        #expect(Self.resolve("PENTAX", "PENTAX K-50", EmbeddedLensFacts(format: .tiff)).rule == .notCovered)
        #expect(Self.resolve(nil, nil).rule == .notCovered)
    }

    @Test("DNG: a non-optional warp or vignette opcode in OpcodeList3 is applied; optional ones and other opcodes are not")
    func dng() {
        func dng(_ opcodes: [EmbeddedLensFacts.DNGOpcode]?, make: String = "RICOH IMAGING COMPANY, LTD.") -> EmbeddedLensDecision {
            Self.resolve(make, "GR III", EmbeddedLensFacts(format: .dng, dngOpcodeList3: opcodes))
        }
        #expect(dng([.init(id: 1, optional: false)]).rule == .dngOpcodeList3)
        #expect(dng([.init(id: 9, optional: false), .init(id: 3, optional: false)]).enabled, "FixVignetteRadial")
        #expect(dng([.init(id: 14, optional: false)]).enabled, "WarpRectilinear2")
        #expect(dng([.init(id: 1, optional: true)]).rule == .dngWithoutOpcodes, "an optional warp may be skipped")
        #expect(dng([.init(id: 9, optional: false)]).rule == .dngWithoutOpcodes, "GainMap is not a lens opcode")
        #expect(dng(nil).rule == .dngWithoutOpcodes)
        // The container decides before the make: a Canon file converted to DNG follows its opcodes.
        #expect(dng([.init(id: 1, optional: false)], make: "Canon").enabled)
    }

    @Test("A Lightroom 'Camera Settings' lens profile turns built-in correction on (unverified); it never turns one off")
    func cameraSettingsProfile() {
        let sony = Self.resolve("SONY", "ILCE-7M3", EmbeddedLensFacts(format: .tiff), profile: "Adobe (Camera Settings)")
        #expect(sony.rule == .lightroomCameraSettings && sony.enabled && !sony.verified)
        let fuji = Self.resolve("FUJIFILM", "X-H1", EmbeddedLensFacts(format: .raf, fujifilmGeometryNonZero: true), profile: "Camera Settings")
        #expect(fuji.rule == .fujifilmGeometry, "already on: the file's own rule stays")
        #expect(Self.resolve("SONY", "ILCE-7M3", EmbeddedLensFacts(format: .tiff), profile: "Sony FE 55mm F1.8 ZA").rule == .sonyInterchangeable)
        // v2: the name Lightroom's panel shows for a built-in profile ("Built-in"); v1 did not read it.
        #expect(Self.resolve("SONY", "ILCE-7M3", EmbeddedLensFacts(format: .tiff), profile: "Built-in").rule == .lightroomCameraSettings)
        #expect(Self.resolve("SONY", "ILCE-7M3", EmbeddedLensFacts(format: .tiff), profile: "Built-in", version: 1).rule == .sonyInterchangeable)
    }

    // MARK: Effective decoder state

    @Test("The recorded value replaces the read-back default where the decoder supports it; otherwise nothing changes")
    func effectiveState() {
        let sonyDefault = LensCorrectionState(supported: true, enabled: true)
        #expect(!sonyDefault.effective(recorded: false).corrects, "Sony E/FE: recorded off wins over Apple's default on")
        #expect(sonyDefault.effective(recorded: nil).corrects, "an earlier process keeps the default")
        let r7 = LensCorrectionState(supported: false, enabled: true)
        #expect(!r7.effective(recorded: false).corrects && !r7.effective(recorded: true).corrects && !r7.effective(recorded: nil).corrects,
                "the R7: Apple does not support it, so it is unchanged whatever is recorded")
        #expect(r7.effective(recorded: false) == r7)
        #expect(LensCorrectionState(supported: true, enabled: false).effective(recorded: true).corrects)
    }

    // MARK: Recipe

    @Test("Round trip: an earlier baseline keeps its bytes; a resolved one records {policy, rule, value}; pins and repins keep it")
    func recipeBytes() throws {
        let legacy = String(decoding: try RecipeEncoder.encode(BaselineRecipe(sourceAssetID: asset)), as: UTF8.self)
        #expect(legacy.contains(#""providerConfig":{"decoderSelection":"providerDefault","kind":"cameraRaw"}"#))
        let decision = Self.resolve("SONY", "ILCE-6000", EmbeddedLensFacts(format: .tiff, sonyDistortionCorrection: 17)).recorded
        let baseline = BaselineRecipe(sourceAssetID: asset, providerConfig: .baseline(for: .raw, builtInLensCorrection: decision))
        let text = String(decoding: try RecipeEncoder.encode(baseline), as: UTF8.self)
        #expect(text.contains(
            #""providerConfig":{"builtInLensCorrection":{"policy":2,"rule":"sonyInterchangeable","value":"off"},"decoderSelection":"providerDefault","kind":"cameraRaw"}"#
        ))
        let pinned = DevelopRecipe(baseline: baseline, exposure: .clamping(hundredths: 10)).pinning(providerID: "apple.cirawfilter", decoderVersion: "8")
        #expect(pinned.providerConfig.builtInLensCorrection == decision)
        let pinnedText = String(decoding: try pinned.encoded(), as: UTF8.self)
        #expect(pinnedText.contains(
            #""providerConfig":{"builtInLensCorrection":{"policy":2,"rule":"sonyInterchangeable","value":"off"},"decoderSelection":"pinned","decoderVersion":"8","kind":"cameraRaw","providerID":"apple.cirawfilter"}"#
        ))
        #expect(pinned.repinned(providerID: "apple.cirawfilter", decoderVersion: "9").providerConfig.builtInLensCorrection == decision)
        // A rendered file never records one.
        #expect(RecipeProviderConfig.baseline(for: .rendered, builtInLensCorrection: decision).builtInLensCorrection == nil)
        #expect(RecipeProviderConfig.rendered().with(builtInLensCorrection: decision) == .rendered())
    }

    @Test("Update to Current Process: an earlier recipe needs the policy; with(builtInLensCorrection:) changes the provider configuration only")
    func processUpdate() throws {
        let legacy = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .clamping(hundredths: 25))
            .pinning(providerID: "apple.cirawfilter", decoderVersion: "8")
        #expect(legacy.needsEmbeddedLensPolicyUpdate)
        let decision = Self.resolve("SONY", "ILCE-7CM2").recorded
        let updated = legacy.with(builtInLensCorrection: decision)
        #expect(!updated.needsEmbeddedLensPolicyUpdate)
        #expect(updated.differsOnlyInProviderConfig(from: legacy))
        #expect(updated.providerConfig.decoderVersion == "8" && updated.providerConfig.isPinned)
        #expect(updated.with(builtInLensCorrection: decision) == updated)
        #expect(!DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset, providerConfig: .rendered()), exposure: .zero).needsEmbeddedLensPolicyUpdate)
    }

    @Test("ADR-103 grain step: a version-1 grain operation (or a v4 one with another seed) is pending; the update keeps Amount, Size and Roughness and needs no input")
    func grainProcessStep() throws {
        let lens = BuiltInLensCorrection(enabled: false, policy: EmbeddedLensPolicy.currentVersion, rule: "notCovered")
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset, providerConfig: .baseline(for: .raw, builtInLensCorrection: lens)),
                                 exposure: .zero).upgradedToCurrentGraph()
        #expect(CurrentProcess.pendingSteps(base).isEmpty)
        let legacy = base.with(grain: try GrainValues(amount: 30, size: 20, roughness: 38, seed: 1_653_368_407, version: 1))
        #expect(CurrentProcess.pendingSteps(legacy) == [.grainVersion] && !ProcessUpdateStep.grainVersion.needsSourceFacts
            && ProcessUpdateStep.embeddedLensPolicy.needsSourceFacts)
        guard case .updated(let updated) = CurrentProcess.update(legacy, inputs: ProcessUpdateInputs()) else {
            Issue.record("not updated"); return
        }
        // ADR-144: the current grain version (4; 5 with ProcessBump2).
        #expect(updated.grain == (try GrainValues(amount: 30, size: 20, roughness: 38, seed: GrainSeed.lightroomLike, version: GrainValues.algorithmVersion)))
        #expect(updated.with(grain: legacy.grain) == legacy, "only grain changed")
        #expect(CurrentProcess.pendingSteps(updated).isEmpty && CurrentProcess.update(updated, inputs: ProcessUpdateInputs()) == .current)
        let otherSeed = base.with(grain: try GrainValues(amount: 30, seed: 7, version: GrainValues.algorithmVersion))
        #expect(CurrentProcess.pendingSteps(otherSeed) == [.grainVersion])
        // Grain stored at amount 0 (no node) is an operation too: it moves with the process.
        let inert = base.with(grain: try GrainValues(amount: 0, size: 60, seed: 7, version: 1))
        #expect(CurrentProcess.pendingSteps(inert) == [.grainVersion])
    }

    // MARK: Decode configuration

    static func inspection(supported: Bool, enabled: Bool) -> RawInspection {
        RawInspection(
            providerID: "apple.cirawfilter", supportedDecoderVersions: ["8"], defaultDecoderVersion: "8", nativeWidth: 6000, nativeHeight: 4000,
            providerOrientation: 1, cameraModelListed: true,
            controls: [ProviderControl(name: "lensCorrection", supported: supported, value: enabled ? 1 : 0),
                       ProviderControl(name: "neutralTemperature", supported: true, value: 5000),
                       ProviderControl(name: "neutralTint", supported: true, value: 0)],
            lensCorrection: LensCorrectionState(supported: supported, enabled: enabled), decodability: .decodable
        )
    }

    @Test("Decode configuration: no recorded value keeps the earlier bytes; the hash changes only when the value changes")
    func decodeConfigBytes() throws {
        let hash = try SHA256Digest(bytes: [UInt8](repeating: 7, count: 32))
        let base = DecodeConfig(sourceHash: hash, inspection: Self.inspection(supported: true, enabled: true), decoderSelection: "providerDefault",
                                osRawIdentity: "25A1", orientation: 1)
        let legacyBytes = try base.encoded()
        #expect(!String(decoding: legacyBytes, as: UTF8.self).contains("builtInLensCorrection"), "an earlier recipe's configuration keeps its bytes")
        #expect(try base.with(builtInLensCorrection: nil).encoded() == legacyBytes)
        let off = base.with(builtInLensCorrection: false)
        let on = base.with(builtInLensCorrection: true)
        #expect(try off.encoded() != legacyBytes && on.encoded() != legacyBytes && off.encoded() != on.encoded())
        #expect(try off.encoded() == base.with(builtInLensCorrection: false).encoded(), "the same value, the same bytes")
        #expect(try off.with(builtInLensCorrection: nil).encoded() == legacyBytes)
        #expect(DecodeConfig.adapterPolicyVersion == 2, "not raised: only configurations that record a value get new bytes")
        // The value the adapter sets on the decoder.
        #expect(base.effectiveValue("lensCorrection") == 1, "earlier process: the read-back default, as before")
        #expect(off.effectiveValue("lensCorrection") == 0 && on.effectiveValue("lensCorrection") == 1)
        #expect(!off.effectiveLensCorrection.corrects && base.effectiveLensCorrection.corrects)
        // Overrides (white balance) keep the recorded value, and the recorded value keeps the overrides.
        var overrides = ProviderOverrides.none
        overrides[.neutralTemperature] = 5600
        overrides[.neutralTint] = 4
        let warmOff = try off.applying(overrides)
        #expect(warmOff.builtInLensCorrection == false && warmOff.overrides == overrides)
        #expect(try base.applying(overrides).with(builtInLensCorrection: false).encoded() == warmOff.encoded())
        // A decoder that does not support the control (the R7): never set, whatever is recorded.
        let r7 = DecodeConfig(sourceHash: hash, inspection: Self.inspection(supported: false, enabled: true), decoderSelection: "providerDefault",
                              osRawIdentity: "25A1", orientation: 1)
        #expect(r7.with(builtInLensCorrection: false).effectiveValue("lensCorrection") == nil && r7.effectiveValue("lensCorrection") == nil)
        #expect(!r7.with(builtInLensCorrection: true).effectiveLensCorrection.corrects)
    }
}

/// ADR-101.4 (orchestrator follow-up 2026-10-24): every writer of a lens profile assigns it without the components the
/// built-in correction covers; and ADR-100.1's Update to Current Process entry point.
@Suite("ADR-101.4 profile parts and ADR-100.1 current process")
struct ADR101ProfilePartAndProcessTests {
    let asset = try! AssetID(string: "00112233-4455-6677-8899-aabbccddeeff")

    static func assignment(_ components: Set<LensComponent>) throws -> LensAssignment {
        let reference = try LensProfileReference(calibAspect: 1.5, calibCrop: 1.0, key: "Fujifilm|XF16-55mm", mountRelation: .native,
                                                 name: "XF16-55mm", source: .lensfun, sourceVersion: "v")
        let resolution = try LensProfileResolution(
            distortion: components.contains(.distortion) ? .poly3(k1: -0.01) : nil,
            tca: components.contains(.chromaticAberration) ? .linear(red: 1.0002, blue: 0.9998) : nil,
            vignetting: components.contains(.vignetting) ? .pa(k1: -0.3, k2: 0.1, k3: 0) : nil,
            flags: [.distortionOutsideCalibratedRange, .vignettingOutsideCalibratedRange], imageCrop: 1.5, orientation: .up, realFocal: 35
        )
        return LensAssignment(profile: reference, resolved: resolution, selection: .auto, shot: .none)
    }

    @Test("Built-in on: the profile keeps vignetting only; built-in off or unsupported: every component; nothing left: no assignment")
    func profilePart() throws {
        let all = try Self.assignment([.distortion, .vignetting, .chromaticAberration])
        let on = BuiltInLensProfileRule.covered(decoder: LensCorrectionState(supported: true, enabled: true), recorded: nil)
        #expect(on == [.distortion, .chromaticAberration])
        let part = try #require(BuiltInLensProfileRule.profilePart(all, covered: on))
        #expect(part.resolved?.has(.vignetting) == true && part.resolved?.has(.distortion) == false && part.resolved?.has(.chromaticAberration) == false)
        #expect(part.resolved?.flags == [.vignettingOutsideCalibratedRange], "the removed components' flags go with them")
        #expect(part.profile == all.profile && part.shot == all.shot)
        // A Sony E/FE file records off: every component applies.
        let sonyOff = BuiltInLensProfileRule.covered(decoder: LensCorrectionState(supported: true, enabled: true),
                                                     recorded: BuiltInLensCorrection(enabled: false, policy: 1, rule: "sonyInterchangeable"))
        #expect(sonyOff.isEmpty && BuiltInLensProfileRule.profilePart(all, covered: sonyOff) == all)
        // The R7: Apple corrects nothing.
        #expect(BuiltInLensProfileRule.covered(decoder: LensCorrectionState(supported: false, enabled: true), recorded: nil).isEmpty)
        // A profile with distortion only: nothing is left for a built-in photo (the photo keeps its look).
        #expect(BuiltInLensProfileRule.profilePart(try Self.assignment([.distortion]), covered: on) == nil)
        // Nothing resolved (no focal length): stored as it is.
        let unresolved = LensAssignment(profile: all.profile, resolved: nil, selection: .auto, shot: .none)
        #expect(BuiltInLensProfileRule.profilePart(unresolved, covered: on) == unresolved)
        // The values the panel and the batch write render vignetting only, so the guard's rule holds.
        let values = LensProfileValues.identity.with(part, enable: true)
        #expect(values.renderedComponents == [.vignetting])
    }

    @Test("Current process: an earlier recipe has the embedded-lens step; the update records the policy and keeps every operation")
    func currentProcess() throws {
        let legacy = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .clamping(hundredths: 40))
            .pinning(providerID: "apple.cirawfilter", decoderVersion: "8")
        #expect(CurrentProcess.pendingSteps(legacy) == [.embeddedLensPolicy] && CurrentProcess.needsUpdate(legacy))
        #expect(CurrentProcess.update(legacy, inputs: ProcessUpdateInputs()) == .missingInput(.embeddedLensPolicy))
        let sony = ProcessUpdateInputs(embeddedLens: EmbeddedLensPolicy.Input(make: "SONY", model: "ILCE-7CM2", facts: EmbeddedLensFacts(format: .tiff)))
        guard case .updated(let updated) = CurrentProcess.update(legacy, inputs: sony) else { Issue.record("not updated"); return }
        #expect(updated.providerConfig.builtInLensCorrection == BuiltInLensCorrection(enabled: false, policy: 2, rule: "sonyInterchangeable"))
        #expect(updated.values == legacy.values && updated.providerConfig.decoderVersion == "8" && updated.differsOnlyInProviderConfig(from: legacy))
        #expect(CurrentProcess.pendingSteps(updated).isEmpty && CurrentProcess.update(updated, inputs: sony) == .current)
        let rendered = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset, providerConfig: .rendered()), exposure: .zero)
        #expect(!CurrentProcess.needsUpdate(rendered))
        #expect(CurrentProcess.historyLabel == "Update to Current Process" && CurrentProcess.settingsItem.isValidToken)
        #expect(DevelopBatchKind.updateProcess.eventLabel(count: 3, allItems: false) == "Update to Current Process")
        #expect(DevelopBatchKind.updateProcess.batchLabel(count: 3, allItems: false) == "Update to Current Process (3 Photos)")
        #expect(DevelopBatchKind.updateProcess.isStreamed)
    }
}

/// EmbeddedLensPolicy v2 versions (ADR-100.1): a v1 recipe keeps its value until Update to Current Process.
@Suite("EmbeddedLensPolicy v2: versions")
struct ADR101PolicyV2VersionTests {
    let asset = try! AssetID(string: "00112233-4455-6677-8899-aabbccddeeff")

    @Test("A v1-recorded recipe keeps its value and is pending; the update resolves it with v2 (the R5 II turns off)")
    func v1RecipesWaitForTheUpdate() throws {
        let r5Input = EmbeddedLensPolicy.Input(make: "Canon", model: "Canon EOS R5m2", facts: EmbeddedLensFacts(format: .isobmff))
        let v1 = EmbeddedLensPolicy.resolve(r5Input, version: 1).recorded
        #expect(v1 == BuiltInLensCorrection(enabled: true, policy: 1, rule: "canonEOSRSupported"))
        let recipe = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset, providerConfig: .baseline(for: .raw, builtInLensCorrection: v1)),
                                   exposure: .clamping(hundredths: 20))
        #expect(recipe.providerConfig.builtInLensCorrection == v1, "the recorded v1 value renders until the update")
        #expect(recipe.needsEmbeddedLensPolicyUpdate && CurrentProcess.pendingSteps(recipe) == [.embeddedLensPolicy])
        guard case .updated(let updated) = CurrentProcess.update(recipe, inputs: ProcessUpdateInputs(embeddedLens: r5Input)) else {
            Issue.record("not updated"); return
        }
        #expect(updated.providerConfig.builtInLensCorrection == BuiltInLensCorrection(enabled: false, policy: 2, rule: "canonEOSRObservedNone"))
        #expect(updated.values == recipe.values && !updated.needsEmbeddedLensPolicyUpdate)
        // A v1 photo whose v2 decision has the same value still records the current policy (its process moves on).
        let sonyInput = EmbeddedLensPolicy.Input(make: "SONY", model: "ILCE-6000", facts: EmbeddedLensFacts(format: .tiff))
        let sonyV1 = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset, providerConfig: .baseline(
            for: .raw, builtInLensCorrection: EmbeddedLensPolicy.resolve(sonyInput, version: 1).recorded)), exposure: .zero)
        guard case .updated(let sonyV2) = CurrentProcess.update(sonyV1, inputs: ProcessUpdateInputs(embeddedLens: sonyInput)) else {
            Issue.record("not updated"); return
        }
        #expect(sonyV2.providerConfig.builtInLensCorrection == BuiltInLensCorrection(enabled: false, policy: 2, rule: "sonyInterchangeable"))
        // ADR-144: with ProcessBump2 the token is grain5 and names presence and basicTone.
        let token = ProcessBump2.shipped ? "process/embeddedLens2/grain5/caAuto2/vignette2/toneCurve2/presence2/basicTone2"
            : "process/embeddedLens2/grain4/caAuto2/vignette2/toneCurve2"
        #expect(EmbeddedLensPolicy.currentVersion == 2 && CurrentProcess.identifier == token, "ADR-140 P5; ADR-144")
    }

    @Test("Only the observed classes differ between v1 and v2; every other rule is the same")
    func onlyObservedClassesChange() {
        let inputs: [EmbeddedLensPolicy.Input] = [
            .init(make: "SONY", model: "ILCE-7CM2", facts: EmbeddedLensFacts(format: .tiff, sonyDistortionCorrection: 1)),
            .init(make: "FUJIFILM", model: "X-H1", facts: EmbeddedLensFacts(format: .raf, fujifilmGeometryNonZero: true)),
            .init(make: "Panasonic", model: "DMC-GX80", facts: EmbeddedLensFacts(format: .rw2)),
            .init(make: "Canon", model: "Canon PowerShot G5 X Mark II", facts: EmbeddedLensFacts(format: .isobmff)),
            .init(make: "Canon", model: "Canon EOS R7", facts: EmbeddedLensFacts(format: .isobmff)),
            .init(make: "NIKON CORPORATION", model: "NIKON D850", facts: EmbeddedLensFacts(format: .tiff)),
        ]
        for input in inputs {
            #expect(EmbeddedLensPolicy.resolve(input, version: 1).rule == EmbeddedLensPolicy.resolve(input).rule, "\(input.model ?? "")")
        }
        for rule in [EmbeddedLensRule.microFourThirds, .fixedLensCompact, .fujifilmGeometry, .sonyInterchangeable] { #expect(rule.verified) }
    }
}
