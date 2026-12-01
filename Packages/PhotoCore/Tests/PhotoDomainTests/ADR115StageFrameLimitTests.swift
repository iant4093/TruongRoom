import Foundation
import Testing
@testable import PhotoDomain

/// ADR-115 area review D-4 (2026-11-02): on the tiled path the output stage (resize, output
/// sharpening, watermark) needs its surfaces within one Metal texture. Its input is the graph output
/// after geometry (INT-1), i.e. the geometry frame O with a crop or any geometry node, not the
/// provider source. The check tested the source's size, so a crop that brought a source wider than
/// 16,384 px within it was still refused. It now tests the stage's input and output sizes.
@Suite("ADR-115 D-4: the tiled path's stage limit applies to the stage input (the geometry frame)")
struct ADR115StageFrameLimitTests {
    /// The planned Lightroom Super Resolution output of the lab (ADR-102 note 6): 19,200 × 12,752.
    static let large = (width: 19_200, height: 12_752)

    static func item(_ settings: ExportSettings, frame: OutputPixelSize?, width: Int = large.width,
                     height: Int = large.height) -> ExportItemDescriptor {
        ExportItemDescriptor(jobID: JobID(), itemID: 0, attempt: 1, width: width, height: height, settings: settings, encoderIdentity: "t",
                             encoderResidentBytes: 0, outputEstimateBytes: 1, geometryFrame: frame)
    }

    static let longEdge2048 = ExportSettings(format: .jpeg).with(resize: ExportResizeSettings(
        mode: .longEdge, a: Decimal(2048), b: nil, unit: .px, dontEnlarge: true, ppi: 240))
    static let sharpenOnly = ExportSettings(format: .jpeg).with(sharpening: ExportSharpeningSettings(medium: .screen, amount: .standard))

    @Test("A crop within 16,384 px of a 19,200 × 12,752 source: long edge 2048 and output sharpening export tiled (refused before)")
    func croppedLargeSourceWithStageTiles() throws {
        let frame = OutputPixelSize(width: 12_000, height: 8_000)
        let resized = Self.item(Self.longEdge2048, frame: frame)
        #expect(resized.hasOutputStage && resized.outputWidth == 2048 && resized.outputHeight == 1365)
        #expect(resized.renderPath == .tiled, "the frame fits one texture, so the stage does")
        #expect(ExportItemDescriptor.tiledStageFits(outputStage: resized.outputStagePlan))
        // Sharpening keeps the frame's size (its float output surface is of the frame); sizes chosen well inside the
        // item budget less ADR-115 D-2's planning allowance, so the memory plan is not what this checks.
        let sharpened = Self.item(Self.sharpenOnly, frame: OutputPixelSize(width: 10_000, height: 6_000))
        #expect(sharpened.hasOutputStage && sharpened.outputWidth == 10_000 && sharpened.renderPath == .tiled)
        // (ADR-115 D-2's planning limit, on fix-export-b1b: 12 GiB less 2 GiB and 64 MiB.)
        #expect(ExportItemDescriptor.tiledNeed(sharpened.tiledEstimate) < (12 << 30) - (2 << 30) - (64 << 20))
        // A frame exactly one texture wide still fits (a 170 MP source).
        let edge = Self.item(Self.sharpenOnly, frame: OutputPixelSize(width: 16_384, height: 6_000), width: 17_000, height: 10_000)
        #expect(edge.renderPath == .tiled)
    }

    @Test("Unchanged where the limit is real: no geometry node, or a frame still wider than 16,384 px, with a stage is refused with the reason; without a stage it tiles")
    func limitStaysWhereItIsReal() {
        // No geometry: the stage reads full-width source bands.
        #expect(Self.item(Self.longEdge2048, frame: nil).renderPath == .refused)
        #expect(Self.item(Self.sharpenOnly, frame: nil).renderPath == .refused)
        // A geometry node whose frame is still too wide (e.g. lens distortion only, no crop).
        #expect(Self.item(Self.longEdge2048, frame: OutputPixelSize(width: 19_200, height: 12_752)).renderPath == .refused)
        #expect(Self.item(Self.sharpenOnly, frame: OutputPixelSize(width: 16_385, height: 9_000)).renderPath == .refused)
        // No stage: tiled, with or without a frame.
        #expect(Self.item(.jpegDefault, frame: nil).renderPath == .tiled)
        #expect(Self.item(.jpegDefault, frame: OutputPixelSize(width: 12_000, height: 8_000)).renderPath == .tiled)
        let reason = ExportRenderPlanner.refusalReason(width: 19_200, height: 12_752, tiledNeed: 0, stage: true)
        #expect(reason.contains("without resize, output sharpening or a watermark"), "\(reason)")
    }

    @Test("The rule reads the stage plan alone: input (frame or source) and output within one texture")
    func ruleOnThePlan() {
        func plan(_ input: (Int, Int), _ output: (Int, Int)) -> OutputStagePlan {
            OutputStagePlan(sourceSize: OutputPixelSize(width: input.0, height: input.1), outputSize: OutputPixelSize(width: output.0, height: output.1),
                            sharpening: OutputSharpenParameters(sigma: 0.5, amount: 0.5))
        }
        #expect(ExportItemDescriptor.tiledStageFits(outputStage: nil))
        #expect(ExportItemDescriptor.tiledStageFits(outputStage: plan((16_384, 16_384), (2048, 2048))))
        #expect(!ExportItemDescriptor.tiledStageFits(outputStage: plan((16_385, 100), (2048, 13))))
        #expect(!ExportItemDescriptor.tiledStageFits(outputStage: plan((100, 16_385), (13, 2048))))
        #expect(!ExportItemDescriptor.tiledStageFits(outputStage: plan((8_000, 8_000), (16_385, 16_385))))
    }
}
