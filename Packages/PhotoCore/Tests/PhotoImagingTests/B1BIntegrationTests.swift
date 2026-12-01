import Foundation
import Testing
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

/// Batch B1-B integration (S10, S11, S12, S15 on batch B1-A): what the S13 mask statistic is
/// keyed on once operations exist on both sides of the sharpen stage. Pure values; no GPU.
@Suite("Batch B1-B integration: the sharpening mask statistic's key with the color and effects operators")
struct B1BIntegrationTests {
    static let config = try! SHA256Digest(bytes: [UInt8](repeating: 7, count: 32))

    static func key(_ values: DevelopValues) -> SharpenAnalysisKey {
        SharpenAnalysisKey(configHash: config, frameWidth: 2048, frameHeight: 1365, values: values)
    }

    /// Sharpening with a mask (the only state that needs the statistic).
    static var sharpened: DevelopValues {
        var values = DevelopValues.identity
        values.sharpen = SharpenValues.defaults.with(.amount, 60).with(.masking, 30)
        return values
    }

    @Test("Every operation before the sharpen stage changes the key: Presence, the tone curve, the color mixer, color grading")
    func upstreamOperationsKeyTheStatistic() {
        let base = Self.sharpened
        var presence = base
        presence.presence = presence.presence.with(.vibrance, 20)
        var curve = base
        curve.toneCurve = curve.toneCurve.with(.highlights, -50)
        var mixer = base
        mixer.colorMixer = mixer.colorMixer.with(.saturation, .orange, 30)
        var grade = base
        grade.colorGrade = grade.colorGrade.with(.range(.shadows, .saturation), 20)
        let keys = [Self.key(base), Self.key(presence), Self.key(curve), Self.key(mixer), Self.key(grade)]
        #expect(Set(keys).count == keys.count, "each upstream operation gives its own statistic")
        // The graph agrees about the order: each of them is a slot before sharpening.
        for slot in [GraphSlot.presence, .toneCurve, .colorMixer, .colorGrade] {
            #expect(slot < GraphSlot.sharpen, "\(slot) is before the sharpen stage")
        }
    }

    @Test("The stages after sharpening do not change the key: an Effects drag reuses the frame's statistic")
    func effectsDoNotKeyTheStatistic() {
        let base = Self.sharpened
        // OP-VIGNETTE-PC-1 (version 1) runs after sharpening. ADR-140 P5: a new vignette is version 2 (VG-1), a scene stage
        // before sharpening, so it is upstream of the statistic and keys it (checked below).
        var vignette = base
        vignette.postCropVignette = (try? VignetteValues(amount: -30, version: 1)) ?? .identity
        var grain = base
        grain.grain = grain.grain.with(.amount, 25, seed: 12345)
        var both = vignette
        both.grain = grain.grain
        #expect(Self.key(vignette) == Self.key(base))
        #expect(Self.key(grain) == Self.key(base))
        #expect(Self.key(both) == Self.key(base))
        #expect(GraphSlot.sharpen < GraphSlot.postCropVignette && GraphSlot.sharpen < GraphSlot.grain)
        var sceneVignette = base
        sceneVignette.postCropVignette = (try? VignetteValues(amount: -30, version: 2)) ?? .identity
        #expect(sceneVignette.postCropVignette.version == 2 && GraphSlot.sceneStage < GraphSlot.sharpen)
        #expect(Self.key(sceneVignette) != Self.key(base), "a version-2 vignette is upstream of the sharpening statistic")
        // Amount, Detail and Masking never did; Radius does (it sets σ).
        var amount = base
        amount.sharpen = amount.sharpen.with(.amount, 90).with(.detail, 50).with(.masking, 70)
        #expect(Self.key(amount) == Self.key(base))
        var radius = base
        radius.sharpen = radius.sharpen.with(.radius, 20)
        #expect(Self.key(radius) != Self.key(base))
    }
}
