import Foundation
import PhotoContracts
import PhotoDomain
@testable import PhotoInterchange
import PhotoParsers
import Testing

/// ADR-101.6 for Lightroom catalogs: the develop settings' `LensProfileName` reaches the embedded-lens policy.
@Suite("ADR-101 Lightroom catalog: the lens profile name for the policy")
struct ADR101LightroomCatalogTests {
    @Test("LensProfileName is read from the catalog's develop settings; absent stays nil")
    func profileName() {
        let adapter = LightroomInterchangeAdapter()
        let named = adapter.adaptDevelopSettings(Array("s = {\nLensProfileEnable = 1,\nLensProfileName = \"Adobe (Camera Settings)\",\n}\n".utf8),
                                                 cameraModel: "ILCE-7M3")
        #expect(named.lightroomLensProfileName == "Adobe (Camera Settings)")
        let plain = adapter.adaptDevelopSettings(Array("s = {\nExposure2012 = 0.5,\n}\n".utf8), cameraModel: "ILCE-7M3")
        #expect(plain.lightroomLensProfileName == nil)
        let decision = EmbeddedLensPolicy.resolve(EmbeddedLensPolicy.Input(
            make: "SONY", model: "ILCE-7M3", facts: EmbeddedLensFacts(format: .tiff), lightroomLensProfileName: named.lightroomLensProfileName
        ))
        #expect(decision.rule == .lightroomCameraSettings && decision.enabled)
    }
}
