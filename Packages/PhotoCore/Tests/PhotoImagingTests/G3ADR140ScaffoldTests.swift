import CoreImage
import Foundation
import PhotoDomain
import Testing
@_spi(Testing) @testable import PhotoImaging

/// ADR-140 packet P0 (scaffold): the scene-stage slot, the node case, the `scene:` carrier, the kernel fields, the
/// frame label and the stubs exist, and nothing renders differently: no value set compiles a
/// scene-stage node, a version-1 vignette keeps its node in the postCropVignette slot, the stubs throw
/// `unsupportedOperation`, and the placeholder shader files add no kernel. Plan: TestWork/tone-slice-plan-2026-11-14/PLAN.md.
/// basicTone version 2 (T9 Contrast) is out of the slice (ADR-120 item 8), so it has no scaffold here.
@Suite("G3 ADR-140 scaffold: scene stage declared, no behaviour change")
struct G3ADR140ScaffoldTests {
    static let image = Pixels.image([0.02, 0.1, 0.3, 1, 1.4, 0.9, 0.2, 1, -0.125, 0, 2047, 1], width: 3, colorSpace: WorkingSpaces.linearRec2020)

    @Test("The scene stage follows exposure; a version-1 vignette compiles to its postCropVignette node, never a scene-stage node")
    func sceneStageSlot() throws {
        #expect(GraphSlot.sceneStage.rawValue == GraphSlot.exposure.rawValue + 1 && GraphSlot.sceneStage < .dehaze)
        #expect(GraphRegistry.entry(for: .postCropVignette).alsoIn == [.sceneStage])
        #expect(GraphRegistry.entry(for: .postCropVignette).canonicalOrder == RecipeOperationKind.allCases.firstIndex(of: .postCropVignette))
        // Version 1 explicitly: since the switch is on (packet P5) a new vignette records version 2 (P3b's compile line).
        let user = try VignetteValues(amount: -9, midpoint: 42, roundness: 0, feather: 70, version: 1)
        let strong = try VignetteValues(amount: -30, midpoint: 45, roundness: 30, feather: 72, highlights: 20, version: 1)
        for vignette in [VignetteValues.identity, user, strong] {
            for exposure in [ExposureValue.zero, .clamping(hundredths: 120), .clamping(hundredths: -75)] {
                let values = DevelopValues(exposure: exposure, basicTone: try BasicToneValues(contrast: 12, whites: 9), postCropVignette: vignette)
                let compiled = DevelopGraph.compile(values)
                #expect(compiled.map(\.slot) == GraphSlot.allCases)
                #expect(compiled[GraphSlot.sceneStage.rawValue].node == nil, "a version-1 vignette has no scene-stage node")
                let vignetteNode: DevelopGraph.Node? = vignette.isRenderIdentity ? nil : .postCropVignette(vignette)
                #expect(compiled[GraphSlot.postCropVignette.rawValue].node == vignetteNode)
                #expect(!DevelopGraph.nodes(values).contains { if case .sceneStage = $0 { true } else { false } })
            }
        }
    }

    @Test("The scene stage never skips: without the kernel library it is resourceUnavailable, another style is unsupportedOperation (P3c filled the stub)")
    func stageRefuses() throws {
        let vignette = try VignetteValues(amount: -9, midpoint: 42, roundness: 0, feather: 70)
        let stage = SceneStageValues(vignette: vignette, exposureHundredths: 50)
        let scene = SceneStageInput(hi: Self.image, lo: nil, identity: "test/sceneTap/1")
        for tap in [nil, scene] {
            let error = caughtPhotoError { _ = try DevelopGraph.applySceneStage(stage, to: Self.image, scene: tap, frame: nil, kernels: nil) }
            #expect(error?.code == .resourceUnavailable && error?.safeDiagnostic == sceneStageUnavailable)
        }
        let colorPriority = SceneStageValues(vignette: try VignetteValues(amount: -9, style: .colorPriority), exposureHundredths: 0)
        #expect(caughtPhotoError { _ = try DevelopGraph.applySceneStage(colorPriority, to: Self.image, scene: nil, frame: nil, kernels: nil) }?.code
            == .unsupportedOperation)
    }

    @Test("A scene tap passed to a graph without a scene-stage node changes nothing: the input object at identity, the same bits otherwise")
    func sceneInputIsInert() throws {
        let scene = SceneStageInput(hi: Self.image.applyingFilter("CIColorInvert"), lo: nil, identity: "test/sceneTap/1")
        #expect(try DevelopGraph.apply(.identity, to: Self.image, scene: scene) === Self.image)
        let values = DevelopValues(exposure: .clamping(hundredths: 250))
        let with = Pixels.renderFloat(try DevelopGraph.apply(values, to: Self.image, scene: scene), context: S04ExposureAndKernelTests.floatContext,
                                      width: 3, colorSpace: WorkingSpaces.linearRec2020)
        let without = Pixels.renderFloat(try DevelopGraph.apply(values, to: Self.image), context: S04ExposureAndKernelTests.floatContext,
                                         width: 3, colorSpace: WorkingSpaces.linearRec2020)
        #expect(zip(with, without).allSatisfy { $0.bitPattern == $1.bitPattern })
    }

    @Test("The library loads with the scene-stage kernels (P3c) and the curve-v2 kernel (P4)", .enabled(if: photoImagingMetallib != nil))
    func placeholderKernels() throws {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        // P3c filled TRSceneKernels.ci.metal and packet P4 TRCurveV2Kernels.ci.metal: both load (their own suites cover them).
        #expect(kernels.sceneStage != nil && kernels.toneCurveV2 != nil)
        #expect(kernels.geometry != nil && kernels.cameraLook != nil && kernels.lensVignetting != nil && kernels.defringe != nil)
        // ADR-140 item 6 set no value of its own (7 was main's, detailBand v2); integrated on ADR-143's 8, ADR-140's RGB kernels
        // moved to rgbHandoffFormat and the integration set 9 once.
        #expect(PhotoImagingKernels.kernelVersion == 10, "ADR-144 P5 (after ADR-140 on ADR-143's 9)")
    }

    @Test("The frame label is declared; the analysis kinds are unchanged")
    func labels() {
        // ADR-144 (packet P3) appends `whitesAnchor` (basicTone v2's Whites anchor blocks); the earlier kinds are unchanged.
        #expect(AnalysisCoefficientKind.allCases.map(\.rawValue) == ["tone", "clarity", "whitesAnchor"])
        #expect(FrameApproximation(rawValue: "sceneStageFallback") == .sceneStageFallback && !FrameApproximation.sceneStageFallback.isProviderPreview)
    }
}
