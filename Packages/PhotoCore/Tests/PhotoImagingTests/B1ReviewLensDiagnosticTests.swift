import CoreImage
import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

/// ADR-115 area review B1-B/B1-C, finding F4: the Option-key sharpening views (Masking, Radius,
/// Detail; DIAG-02, doc 28) go through the photo's own geometry node, **lens geometry included**,
/// so they lie over the lens-corrected photo. Before the fix a photo whose only geometry was a
/// lens correction showed the views uncorrected (identical to the photo without the correction).
@Suite("B1 review F4: sharpening views follow the lens geometry", .serialized)
struct B1ReviewLensDiagnosticTests {
    @Test("Masking, Radius and Detail of a photo with Manual Distortion −50 are the lens-corrected views, not the uncorrected ones",
          .enabled(if: photoImagingMetallib != nil))
    func viewsFollowTheLens() async throws {
        let engine = try S09bFitRefinementTests.engine()
        defer { engine.shutdown() }
        let source = S09bFitRefinementTests.source(0xF4)
        _ = try engine.materializeTestPattern(for: source, width: 640, height: 426)
        let plainValues = B1BIntegrationTests.sharpened
        var lensValues = plainValues
        lensValues.lensManual = LensManualValues.identity.with(.distortion, -50)
        try #require(!lensValues.lens.isGeometryIdentity)
        let photo = try await engine.render(S09bFitRefinementTests.request(source, recipe: "f4-lens", values: lensValues, canvas: (320, 320)))
        for view in SharpenDiagnosticView.allCases where view != .amount {
            let diagnostic = DiagnosticKind.sharpening(view, controlID: "sharpen.masking", gestureID: UUID())
            let plain = try await engine.render(S09bFitRefinementTests.request(
                source, recipe: "f4-plain", values: plainValues, canvas: (320, 320), diagnostic: diagnostic
            ))
            let corrected = try await engine.render(S09bFitRefinementTests.request(
                source, recipe: "f4-lens", values: lensValues, canvas: (320, 320), diagnostic: diagnostic
            ))
            #expect(corrected.imageWidth == photo.imageWidth && corrected.imageHeight == photo.imageHeight, "\(view.rawValue): the photo's shown frame")
            #expect(corrected.texture.width == photo.texture.width && corrected.texture.height == photo.texture.height, "\(view.rawValue)")
            #expect(readTexture(corrected.texture) != readTexture(plain.texture),
                    "\(view.rawValue): the view goes through the lens warp (before the fix it equalled the uncorrected view)")
        }
    }
}
