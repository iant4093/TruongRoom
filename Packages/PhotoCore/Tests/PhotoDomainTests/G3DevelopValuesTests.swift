import Foundation
import PhotoDomain
import Testing

/// G3: `DevelopValues` is the one carrier of operation values between layers. It is resolved
/// from a recipe, is not an identity, and round-trips through `DevelopRecipe.with(values:)`
/// without touching the provider configuration, the accepted artifacts or the graph version.
@Suite("G3 domain: the operation values carrier")
struct G3DevelopValuesTests {
    let asset = try! AssetID(string: "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0")

    @Test("Identity: the default carrier is every operation at identity, and a baseline's values are it")
    func identity() throws {
        #expect(DevelopValues() == .identity && DevelopValues.identity.isIdentity)
        #expect(DevelopValues.identity.exposure == .zero && DevelopValues.identity.basicTone == .identity)
        #expect(DevelopValues.identity.crop == .identity && !DevelopValues(crop: CropValues.identity.rotated(clockwise: true)).isIdentity)
        #expect(DevelopValues.identity.perspective == .identity && !DevelopValues(perspective: PerspectiveValues.identity.with(.vertical, 5)).isIdentity)
        #expect(DevelopValues.identity.lensProfile == .identity && !DevelopValues(lensProfile: LensProfileValues.identity.with(enabled: true)).isIdentity)
        #expect(DevelopValues.identity.lensManual == .identity && !DevelopValues(lensManual: LensManualValues.identity.with(.vignettingMidpoint, 30)).isIdentity)
        let baseline = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero)
        #expect(baseline.values == .identity && baseline.values.isIdentity)
        #expect(!DevelopValues(exposure: .clamping(hundredths: 1)).isIdentity)
        #expect(!DevelopValues(basicTone: try BasicToneValues(blacks: -1)).isIdentity)
    }

    @Test("A recipe's values are its operations' values; with(values:) changes only them")
    func roundTrip() throws {
        let hash = try SHA256Digest(bytes: [UInt8](repeating: 0xAB, count: 32))
        let tone = try BasicToneValues(contrast: 12, whites: 9, blacks: -5)
        for version in [UInt32(1), 2, 3] {
            let recipe = DevelopRecipe(
                sourceAssetID: asset, providerConfig: .pinned(providerID: "apple.cirawfilter", decoderVersion: "9"),
                exposure: .clamping(hundredths: 37),
                acceptedArtifacts: [AcceptedArtifactReference(hash: hash, role: "mask", formatID: "test.f32", formatVersion: 1)],
                basicTone: version == 1 ? .identity : tone, graphVersion: version
            )
            #expect(recipe.values == DevelopValues(exposure: .clamping(hundredths: 37), basicTone: version == 1 ? .identity : tone))
            #expect(recipe.with(values: recipe.values) == recipe, "its own values: the same recipe")
            let changed = recipe.with(values: DevelopValues(exposure: .clamping(hundredths: -150)))
            #expect(changed.values == DevelopValues(exposure: .clamping(hundredths: -150)))
            #expect(changed.providerConfig == recipe.providerConfig && changed.acceptedArtifacts == recipe.acceptedArtifacts)
            #expect(changed.graphVersion == version && changed.sourceAssetID == recipe.sourceAssetID)
            #expect(recipe.with(values: .identity).operations.isEmpty)
        }
    }

    @Test("The carrier is not an identity: equal values under another pin or graph version are different recipes")
    func notAnIdentity() throws {
        let values = DevelopValues(exposure: .clamping(hundredths: 50), basicTone: try BasicToneValues(whites: 20))
        let unpinned = DevelopRecipe(sourceAssetID: asset, providerConfig: RecipeProviderConfig(), exposure: .zero, graphVersion: 3)
            .with(values: values)
        let pinned = unpinned.pinning(providerID: "apple.cirawfilter", decoderVersion: "9")
        let older = DevelopRecipe(sourceAssetID: asset, providerConfig: RecipeProviderConfig(), exposure: .zero, graphVersion: 2)
            .with(values: values)
        #expect(unpinned.values == pinned.values && unpinned.values == older.values)
        #expect(unpinned != pinned && unpinned != older)
        #expect(try unpinned.encoded() != pinned.encoded() && unpinned.encoded() != older.encoded())
    }

    @Test("Every available operation kind has its field in the carrier (a slice that makes a kind available adds it here)")
    func everyAvailableKindIsCarried() throws {
        // One non-identity value per available kind, set through the carrier alone.
        var values = DevelopValues.identity
        values.exposure = .clamping(hundredths: 37)
        values.basicTone = try BasicToneValues(contrast: 12)
        values.whiteBalance = try WhiteBalanceSetting(mode: .custom, temperature: 5300, tint: 16) // S08
        values.noiseReduction = try NoiseReductionValues(color: 60) // S13
        values.sharpen = try SharpenValues(amount: 40) // S13
        values.detailBand = try DetailBandValues(texture: 11, clarity: -12) // S14
        values.dehaze = try DehazeValues(amount: 18) // ADR-130
        values.presence = try PresenceValues(vibrance: 11)
        values.colorMixer = ColorMixerValues.identity.with(.saturation, .orange, -20)
        values.toneCurve = ToneCurveValues.identity.with(.highlights, -50)
        values.colorGrade = ColorGradeValues.identity.with(.range(.shadows, .saturation), 20)
        values.postCropVignette = VignetteValues.identity.with(.amount, -30)
        values.grain = GrainValues.identity.with(.amount, 25, seed: 1_653_368_407)
        values.crop = CropValues.identity.rotated(clockwise: true) // S16
        values.perspective = PerspectiveValues.identity.with(.vertical, -12) // S16b
        values.lensProfile = LensProfileValues.identity.with(enabled: true) // S17b
        values.lensManual = LensManualValues.identity.with(.distortion, 10) // S17b
        values.cameraLook = CameraLookValues(look: try CameraLookReference(id: "test.synthetic.a", version: 1,
                                                                           sha256: SHA256Digest(bytes: [UInt8](repeating: 0x5E, count: 32)))) // S18a
        values.caAuto = CAAutoValues(enabled: true) // S17c (missing here until S17d: the list must equal availableKinds)
        values.defringe = DefringeValues.identity.with(.purpleAmount, 5) // S17d
        let recipe = DevelopRecipe(sourceAssetID: asset, providerConfig: RecipeProviderConfig(), exposure: .zero, graphVersion: 3)
            .with(values: values)
        #expect(recipe.operationKinds == GraphRegistry.availableKinds, "\(recipe.operationKinds) vs \(GraphRegistry.availableKinds)")
    }
}
