import Foundation
import Testing
@testable import PhotoDomain

/// S04b (D4-2, WF-05): the decoder-selection rule, the upgrade candidate, the re-pin of a recipe,
/// the "renders differently" test Develop re-opens on, and the test-only offer simulation.
@Suite("S04b domain: pinned decoder selection and the upgrade")
struct S04bDecoderPinTests {
    static let provider = "apple.cirawfilter"

    static func inspection(offered: [String], defaultVersion: String, readBack: String? = nil, decodable: Bool = true,
                           controls: [ProviderControl] = []) -> RawInspection {
        RawInspection(
            providerID: provider, supportedDecoderVersions: offered, defaultDecoderVersion: defaultVersion, nativeWidth: 6000,
            nativeHeight: 4000, providerOrientation: 1, cameraModelListed: true, controls: controls,
            lensCorrection: LensCorrectionState(supported: false, enabled: false),
            decodability: decodable ? .decodable : .unsupported(.noDecoderVersion), readBackDecoderVersion: readBack
        )
    }

    static func pinned(_ version: String, provider: String = provider) -> RecipeProviderConfig {
        .pinned(providerID: provider, decoderVersion: version)
    }

    static func source(_ raw: RawInspection, unavailable: String? = nil) -> SourceInspection {
        let config = unavailable == nil
            ? DecodeConfig(sourceHash: try! SHA256Digest(bytes: [UInt8](repeating: 7, count: 32)), inspection: raw,
                           decoderSelection: raw.readBackDecoderVersion == raw.defaultDecoderVersion ? "providerDefault" : "pinned",
                           osRawIdentity: "26A434", orientation: 1)
            : nil
        return SourceInspection(inspection: raw, config: config, configHash: nil, declaredSizeMismatch: false, orientationMismatch: false,
                                unavailableDecoder: unavailable)
    }

    // MARK: The selection matrix

    @Test("Unpinned resolves the current default; a pin equal to the default uses the default inspection")
    func unpinnedAndDefault() {
        let raw = Self.inspection(offered: ["7", "8", "9"], defaultVersion: "9")
        #expect(DecoderSelection.resolve(nil, inspection: raw) == .providerDefault(version: "9"))
        #expect(DecoderSelection.resolve(RecipeProviderConfig(), inspection: raw) == .providerDefault(version: "9"))
        #expect(DecoderSelection.resolve(Self.pinned("9"), inspection: raw) == .providerDefault(version: "9"))
    }

    @Test("Pinned 8 under default 9 renders with 8; pinned 7 while 7 is offered renders with 7")
    func pinnedOffered() {
        let raw = Self.inspection(offered: ["7", "8", "9"], defaultVersion: "9")
        #expect(DecoderSelection.resolve(Self.pinned("8"), inspection: raw) == .pinned(version: "8"))
        #expect(DecoderSelection.resolve(Self.pinned("7"), inspection: raw) == .pinned(version: "7"))
    }

    @Test("Pinned 7 when 7 is not offered, or another provider's pin: unavailable, never another decoder")
    func pinnedUnavailable() {
        let raw = Self.inspection(offered: ["8", "9"], defaultVersion: "9")
        #expect(DecoderSelection.resolve(Self.pinned("7"), inspection: raw) == .unavailable(version: "7"))
        #expect(DecoderSelection.resolve(Self.pinned("9", provider: "other.provider"), inspection: raw) == .unavailable(version: "9"))
        #expect(DecoderSelection.resolve(Self.pinned("7"), inspection: raw).isUnavailable)
    }

    // MARK: The upgrade candidate

    @Test("A candidate exists only for a pin that is not the default: unavailable flagged, target the default")
    func candidates() {
        let raw = Self.inspection(offered: ["8", "9"], defaultVersion: "9")
        #expect(DecoderUpgradeCandidate.make(nil, inspection: raw) == nil, "unpinned photos follow the default")
        #expect(DecoderUpgradeCandidate.make(Self.pinned("9"), inspection: raw) == nil, "already on the default")
        let older = DecoderUpgradeCandidate.make(Self.pinned("8"), inspection: raw)
        #expect(older == DecoderUpgradeCandidate(providerID: Self.provider, pinnedVersion: "8", targetVersion: "9", pinnedUnavailable: false))
        let gone = DecoderUpgradeCandidate.make(Self.pinned("7"), inspection: raw)
        #expect(gone == DecoderUpgradeCandidate(providerID: Self.provider, pinnedVersion: "7", targetVersion: "9", pinnedUnavailable: true))
        let undecodable = Self.inspection(offered: [], defaultVersion: "none", decodable: false)
        #expect(DecoderUpgradeCandidate.make(Self.pinned("7"), inspection: undecodable) == nil, "nothing to update to")
    }

    // MARK: The re-pin

    @Test("repinned replaces only the pin; pinning keeps an existing pin; the store invariant holds")
    func repin() throws {
        let asset = AssetID()
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: ExposureValue.clamping(hundredths: 50))
            .with(basicTone: BasicToneValues.identity.with(.contrast, 20)).with(whiteBalance: .clamping(mode: .custom, temperature: 5200, tint: 8))
            .pinning(providerID: Self.provider, decoderVersion: "8")
        #expect(base.pinning(providerID: Self.provider, decoderVersion: "9").providerConfig.decoderVersion == "8")
        let upgraded = base.repinned(providerID: Self.provider, decoderVersion: "9")
        #expect(upgraded.providerConfig == Self.pinned("9"))
        #expect(upgraded.values == base.values && upgraded.graphVersion == base.graphVersion && upgraded.acceptedArtifacts == base.acceptedArtifacts)
        #expect(upgraded.differsOnlyInProviderConfig(from: base))
        #expect(!base.with(exposure: .clamping(hundredths: 10)).differsOnlyInProviderConfig(from: base), "a value change is not a re-pin")
        let bytes = try RecipeEncoder.encode(upgraded)
        let text = String(decoding: bytes, as: UTF8.self)
        #expect(text.contains(#""providerConfig":{"decoderSelection":"pinned","decoderVersion":"9","kind":"cameraRaw","providerID":"apple.cirawfilter"}"#))
    }

    // MARK: Develop's re-open test

    @Test("rendersDifferently: a first edit pinning the default is no change; an upgrade, its undo and an unavailable pin are")
    func rendersDifferently() {
        let raw = Self.inspection(offered: ["7", "8", "9"], defaultVersion: "9")
        let base = Self.source(raw)
        #expect(!DecoderSelection.rendersDifferently(nil, than: base))
        #expect(!DecoderSelection.rendersDifferently(Self.pinned("9"), than: base), "first edit pins the rendered default")
        #expect(DecoderSelection.rendersDifferently(Self.pinned("8"), than: base), "undo of an upgrade to 9 returns to 8")
        let pinned8 = Self.source(Self.inspection(offered: ["7", "8", "9"], defaultVersion: "9", readBack: "8"))
        #expect(!DecoderSelection.rendersDifferently(Self.pinned("8"), than: pinned8))
        #expect(DecoderSelection.rendersDifferently(Self.pinned("9"), than: pinned8), "the upgrade to 9")
        let gone = Self.source(Self.inspection(offered: ["8", "9"], defaultVersion: "9"), unavailable: "7")
        #expect(!DecoderSelection.rendersDifferently(Self.pinned("7"), than: gone))
        #expect(DecoderSelection.rendersDifferently(Self.pinned("9"), than: gone), "after the upgrade the photo re-opens")
    }

    @Test("DecodeConfig decodes with the read-back version; a default inspection's bytes are unchanged by S04b")
    func decodeConfigVersion() throws {
        let raw = Self.inspection(offered: ["8", "9"], defaultVersion: "9")
        #expect(raw.readBackDecoderVersion == "9")
        let defaultConfig = try #require(Self.source(raw).config)
        #expect(defaultConfig.decoderVersion == "9" && defaultConfig.decoderSelection == "providerDefault")
        let pinnedRaw = Self.inspection(offered: ["8", "9"], defaultVersion: "9", readBack: "8")
        let pinnedConfig = try #require(Self.source(pinnedRaw).config)
        #expect(pinnedConfig.decoderVersion == "8" && pinnedConfig.decoderSelection == "pinned")
        let pinnedBytes = try pinnedConfig.encoded()
        let defaultBytes = try defaultConfig.encoded()
        #expect(pinnedBytes != defaultBytes, "a pinned decoder has its own configuration bytes (and keys)")
        #expect(pinnedRaw.renderingDecoder(for: nil) == "8", "a pinned inspection answers with its own decoder (S13 rule)")
    }

    @Test("S13's Luminance rule follows the pinned decoder's inspection (8 under default 9 applies; 7 refuses)")
    func luminanceFollowsPin() throws {
        let control = ProviderControl(name: "luminanceNoiseReductionAmount", supported: true, value: 0.2)
        let pinned8 = Self.inspection(offered: ["7", "8", "9"], defaultVersion: "9", readBack: "8", controls: [control])
        #expect(pinned8.supports(.luminanceNoiseReductionAmount))
        let pinned7 = Self.inspection(offered: ["7", "8", "9"], defaultVersion: "9", readBack: "7", controls: [control])
        #expect(!pinned7.supports(.luminanceNoiseReductionAmount))
    }

    // MARK: Texts

    @Test("Texts name the decoders, say the look may change and never say AI")
    func texts() {
        #expect(DecoderUpgradeText.unavailable("8") == "Edited with Apple RAW decoder 8, which this macOS no longer offers")
        #expect(DecoderUpgradeText.command("9") == "Update to Apple RAW decoder 9…")
        #expect(DecoderUpgradeText.historyLabel(from: "8", to: "9") == "Update to Apple RAW decoder 9 (from 8)")
        #expect(DecoderUpgradeText.batchLabel(targets: ["9"], count: 1) == "Update to Apple RAW Decoder 9 (1 Photo)")
        #expect(DecoderUpgradeText.batchLabel(targets: ["9", "8"], count: 3) == "Update to Current Apple RAW Decoder (3 Photos)")
        let notes = [DecoderUpgradeText.lookMayChange(from: "8", to: "9"), DecoderUpgradeText.updated(from: "8", to: "9", fromOffered: false)]
        for note in notes {
            #expect(note.contains("8") && note.contains("9"))
            #expect(note.range(of: #"\bAI\b"#, options: .regularExpression) == nil)
        }
        #expect(notes[0].contains("look different"))
        #expect(notes[1].contains("look may have changed"))
        #expect(EditCommandKind.all.contains(EditCommandKind.decoderUpgrade))
        #expect(BatchKindName.changesRecipe(BatchKindName.decoderUpgrade) && !BatchKindName.changesRecipe(BatchKindName.metadataSet))
    }

    // MARK: The test-only simulation

    @Test("DecoderOfferSimulation parses its argument and applies a default and withdrawn versions")
    func simulation() throws {
        let both = try #require(DecoderOfferSimulation(argument: "default=9;withdraw=8,7"))
        #expect(both.defaultVersion == "9" && both.withdrawn == ["7", "8"])
        #expect(DecoderOfferSimulation(argument: "") == nil)
        #expect(DecoderOfferSimulation(argument: "default=") == nil)
        #expect(DecoderOfferSimulation(argument: "speed=9") == nil)
        let applied = both.apply(offered: ["6", "7", "8", "9"], providerDefault: "8")
        #expect(applied.offered == ["6", "9"] && applied.defaultVersion == "9")
        let onlyDefault = try #require(DecoderOfferSimulation(argument: "default=9"))
        #expect(onlyDefault.apply(offered: ["7", "8"], providerDefault: "8").defaultVersion == "8", "a default the file does not offer is ignored")
        let withdrawDefault = try #require(DecoderOfferSimulation(argument: "withdraw=8"))
        let withdrawn = withdrawDefault.apply(offered: ["7", "8", "9"], providerDefault: "8")
        #expect(withdrawn.offered == ["7", "9"] && withdrawn.defaultVersion == "9", "the highest remaining version")
        #expect(withdrawDefault.apply(offered: ["8"], providerDefault: "8").defaultVersion == nil)
    }
}
