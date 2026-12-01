import Foundation
import PhotoContracts
import PhotoDomain
import PhotoInterchange
import PhotoParsers
import Testing

/// ADR-101.6: Lightroom writes nothing for built-in lens correction, so TruongRoom's XMP export carries
/// nothing either; on import the decision is the policy's, with the sidecar's lens profile name as input.
@Suite("ADR-101 XMP: nothing exported; the lens profile name is read for the policy")
struct ADR101InterchangeTests {
    @Test("Export: the lens fields never include a built-in correction field or a profile name")
    func exportCarriesNothing() throws {
        let fields = LensXMPMapping.exportFields(profile: .identity, manual: .identity, caAuto: .identity).map(\.field)
        #expect(fields.allSatisfy { !$0.localizedCaseInsensitiveContains("builtin") && !$0.localizedCaseInsensitiveContains("embedded") })
        #expect(!fields.contains("LensProfileName") && !fields.contains("LensProfileIsEmbedded"))
        // The recorded value lives in the provider configuration, which no value-based writer (presets, sidecars) reads.
        let recipe = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID(), providerConfig: .baseline(
            for: .raw, builtInLensCorrection: BuiltInLensCorrection(enabled: true, policy: 1, rule: "fujifilmGeometry")
        )), exposure: .zero)
        #expect(recipe.values == DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: recipe.sourceAssetID), exposure: .zero).values)
    }

    @Test("Import: the sidecar's crs:LensProfileName reaches the policy input (Camera Settings → on, unverified)")
    func importProfileName() throws {
        let base = String(decoding: try Vectors.bytes("sidecars/sc-01-as-shot-exposure.xmp"), as: UTF8.self)
        let named = base.replacingOccurrences(of: #"crs:ProcessVersion="15.4""#,
                                              with: #"crs:ProcessVersion="15.4" crs:LensProfileName="Adobe (Camera Settings)""#)
        #expect(named != base)
        let bytes = Array(named.utf8)
        let file = SidecarFileBytes(bytes: bytes, sha256: try SHA256Digest(bytes: ParserSHA256.digest(bytes)), byteLength: Int64(bytes.count),
                                    modificationNanoseconds: 1, inode: 1)
        let photo = SidecarPhotoContext(originalFileName: "DSC00001.ARW", cameraModel: "ILCE-7M3", orientation: 1)
        let adaptation = SidecarInterchangeAdapter().adapt(file, sidecarFileName: "DSC00001.xmp", photo: photo)
        #expect(adaptation.lightroomLensProfileName == "Adobe (Camera Settings)")
        let decision = EmbeddedLensPolicy.resolve(EmbeddedLensPolicy.Input(
            make: "SONY", model: "ILCE-7M3", facts: EmbeddedLensFacts(format: .tiff), lightroomLensProfileName: adaptation.lightroomLensProfileName
        ))
        #expect(decision.rule == .lightroomCameraSettings && decision.enabled && !decision.verified)
        let plain = SidecarInterchangeAdapter().adapt(
            SidecarFileBytes(bytes: Array(base.utf8), sha256: try SHA256Digest(bytes: ParserSHA256.digest(Array(base.utf8))),
                             byteLength: Int64(base.utf8.count), modificationNanoseconds: 1, inode: 1),
            sidecarFileName: "DSC00001.xmp", photo: photo
        )
        #expect(plain.lightroomLensProfileName == nil)
    }
}
