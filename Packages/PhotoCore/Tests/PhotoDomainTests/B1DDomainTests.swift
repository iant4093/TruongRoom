import Foundation
import Testing
@testable import PhotoDomain

/// Batch B1-D integration (S21a–S21d on S06/S07 phase 2 and batches A to C): the pure rules that
/// tie the export formats, the output stage and the export memory accounting together.
@Suite("Batch B1-D domain: render precision by output depth, output-stage estimates, source and output limits")
struct B1DDomainTests {
    static let r7 = (width: 6960, height: 4640)

    static func descriptor(_ settings: ExportSettings, width: Int = r7.width, height: Int = r7.height) -> ExportItemDescriptor {
        ExportItemDescriptor(jobID: JobID(), itemID: 0, attempt: 1, width: width, height: height, settings: settings,
                             encoderIdentity: "t", encoderResidentBytes: 0, outputEstimateBytes: 1, cameraModel: "Canon EOS R7")
    }

    static func resize(_ mode: ExportResizeMode, _ a: String, dontEnlarge: Bool = true) -> ExportResizeSettings {
        ExportResizeSettings(mode: mode, a: Decimal(string: a), b: nil, unit: .px, dontEnlarge: dontEnlarge, ppi: 240)
    }

    @Test("ADR-111: every S21a format and depth picks its provider precision through ExportRenderPrecision — full float at every depth")
    func precisionOfEveryFormatAndDepth() {
        var fullFloat: [String] = []
        for format in ExportFormat.allCases {
            for depth in format.bitDepths {
                let settings = ExportSettings(format: format).with(bitDepth: depth)
                #expect(settings.bitDepth == depth, "\(format) offers \(depth)-bit")
                let item = Self.descriptor(settings)
                #expect(item.bitDepth == depth)
                #expect(item.renderPrecision == ExportRenderPrecision(outputBitDepth: depth), "\(format) \(depth)")
                #expect(item.renderPrecision == .fullFloat, "\(format) \(depth)")
                // The raster of a 10-bit output is 16-bit, so the render request (which carries the
                // raster depth) selects the same precision as the descriptor (which carries the output's).
                #expect(ExportRenderPrecision(outputBitDepth: settings.rasterBitDepth) == item.renderPrecision, "\(format) \(depth)")
                // The provider phase carries the full-float extra at every depth (ADR-111).
                let pixels = Self.r7.width * Self.r7.height
                let decode = ExportItemDescriptor.decodeBytesPerPixel + ExportItemDescriptor.fullFloatDecodeExtraBytesPerPixel
                #expect(item.estimate.residentBytes == pixels * (decode + ExportItemDescriptor.floatSurfaceBytesPerPixel), "\(format) \(depth)")
                if depth > 8 { fullFloat.append("\(format.rawValue)\(depth)") }
            }
        }
        #expect(Set(fullFloat) == ["tiff16", "png16", "heic10", "avif10", "jxl16"], "\(fullFloat)")
    }

    @Test("An item with an output stage keeps the full-float provider phase, is marked as its own population, and the stage's seeds stay below the provider phase at 2048")
    func outputStageKeepsProviderPhase() {
        let sharpening = ExportSharpeningSettings(medium: .screen, amount: .standard)
        let plain = Self.descriptor(ExportSettings(format: .tiff))
        #expect(!plain.hasOutputStage && plain.outputWidth == Self.r7.width && plain.outputHeight == Self.r7.height)

        let resized = Self.descriptor(ExportSettings(format: .tiff).with(resize: Self.resize(.longEdge, "2048")).with(sharpening: sharpening))
        #expect(resized.hasOutputStage && resized.outputWidth == 2048 && resized.renderPath == .wholeFrame)
        #expect(resized.renderPrecision == .fullFloat)
        #expect(resized.estimate.residentBytes == plain.estimate.residentBytes, "the provider phase (with the full-float extra) dominates a downscale")

        let sharpenedOnly = Self.descriptor(ExportSettings(format: .jpeg).with(sharpening: sharpening))
        #expect(sharpenedOnly.hasOutputStage && sharpenedOnly.outputWidth == Self.r7.width, "sharpening alone runs the stage at the source size")

        // Don't enlarge on a larger target is the identity: the S06 path, not a stage item.
        let identity = Self.descriptor(ExportSettings(format: .jpeg).with(resize: Self.resize(.longEdge, "9000")))
        #expect(!identity.hasOutputStage && identity.estimate == Self.descriptor(.jpegDefault).estimate)
    }

    @Test("ADR-102: the path is about the source decode — downsizing a 108 MP source does not make it whole-frame; an output stage never makes a source refused that fits a path")
    func sourcePathIgnoresDownsizing() {
        let small = ExportSettings(format: .jpeg).with(resize: Self.resize(.longEdge, "2048"))
        // ADR-106 (12 GiB per item): a 108 MP source of an unmeasured body does not fit whole-frame
        // (122 B per pixel first-item need); a 2048 px output does not change that.
        let large = ExportItemDescriptor(jobID: JobID(), itemID: 0, attempt: 1, width: 12_000, height: 9_000, settings: small, encoderIdentity: "t",
                                         encoderResidentBytes: 0, outputEstimateBytes: 1)
        #expect(large.renderPath == .tiled, "108 MP source, 2048 px output: still the decode of 108 MP, tiled")
        #expect(large.outputWidth == 2048 && large.hasOutputStage)
        let d850 = ExportItemDescriptor(jobID: JobID(), itemID: 0, attempt: 1, width: 8256, height: 5504, settings: small, encoderIdentity: "t",
                                        encoderResidentBytes: 0, outputEstimateBytes: 1, cameraModel: "NIKON D850")
        #expect(d850.renderPath == .wholeFrame, "ADR-106: 45 MP fits the 12 GiB item budget whole-frame")
        let edge = Self.descriptor(small, width: 7200, height: 5000)
        #expect(edge.renderPath == .wholeFrame)
        #expect(Self.descriptor(.jpegDefault, width: 7201, height: 5000).renderPath != .refused, "ADR-102: no 36 MP ceiling")
        // A stage needs its surfaces within one texture: a source wider than 16,384 px with a resize is refused, without one it tiles.
        let wide = ExportItemDescriptor(jobID: JobID(), itemID: 0, attempt: 1, width: 17_000, height: 2_000, settings: small,
                                        encoderIdentity: "t", encoderResidentBytes: 0, outputEstimateBytes: 1)
        #expect(wide.renderPath == .refused)
        let plain = ExportItemDescriptor(jobID: JobID(), itemID: 0, attempt: 1, width: 17_000, height: 2_000, settings: .jpegDefault,
                                         encoderIdentity: "t", encoderResidentBytes: 0, outputEstimateBytes: 1)
        #expect(plain.renderPath == .tiled)
    }

    @Test("ADR-115 D-3: the output has no megapixel limit (ADR-102: no ceiling); an R7 frame enlarges to 62 MP and 129 MP, and those items' estimates are inside the export budget")
    func outputLimitIsNotTheSourceLimit() throws {
        #expect(ExportResizeLimits.maximumMegapixels == ExportLimits.maximumDimension * ExportLimits.maximumDimension / 1_000_000)
        let twice = ExportSettings(format: .tiff).with(resize: Self.resize(.percent, "200", dontEnlarge: false))
        let twicePlan = try twice.outputStagePlan(sourceWidth: Self.r7.width, sourceHeight: Self.r7.height).get()
        #expect(twicePlan.outputSize == OutputPixelSize(width: Self.r7.width * 2, height: Self.r7.height * 2))
        let twiceItem = Self.descriptor(twice)
        #expect(twiceItem.renderPath != .refused && twiceItem.hasOutputStage && twiceItem.outputWidth == twicePlan.outputSize.width)
        #expect(twiceItem.estimate.residentBytes + twiceItem.estimate.scratchBytes < ExportLimits.exportMemoryBudgetBytes)
        let enlarge = ExportSettings(format: .tiff).with(resize: Self.resize(.megapixels, "62", dontEnlarge: false))
        let plan = try enlarge.outputStagePlan(sourceWidth: Self.r7.width, sourceHeight: Self.r7.height).get()
        #expect(plan.outputSize.pixels > 36_000_000 && plan.outputSize.pixels <= 62_000_000, "\(plan.outputSize)")
        let item = Self.descriptor(enlarge)
        #expect(item.renderPath == .wholeFrame && item.hasOutputStage && item.outputWidth == plan.outputSize.width)
        #expect(item.estimate.residentBytes + item.estimate.scratchBytes < ExportLimits.exportMemoryBudgetBytes)
        // 40 MP is between the two limits: allowed as an output (it would be refused as a source).
        let forty = ExportSettings(format: .jpeg).with(resize: Self.resize(.megapixels, "40", dontEnlarge: false))
        let size = try forty.resize.outputSize(sourceWidth: Self.r7.width, sourceHeight: Self.r7.height).get()
        #expect(size.pixels > 36_000_000 && size.pixels <= 40_000_000)
    }

    @Test("The seeds for the local operators of batches A to C (Clarity's fit analysis, the mask statistic and halo bands, the grain field band) never displace the provider phase at an admitted size")
    func localOperatorSeedsStayBelowTheProviderPhase() {
        #expect(ExportItemDescriptor.localOperatorSeedBands == 4 && ExportItemDescriptor.clarityFitSeedPixels == 2560 * 1920)
        for (width, height) in [(6000, 4000), (6960, 4640), (7200, 5000), (4640, 6960)] {
            for depth in [8, 16] {
                let estimate = ExportItemDescriptor.estimate(width: width, height: height, bitDepth: depth, encoderResidentBytes: 0,
                                                             outputEstimateBytes: 1)
                let decode = ExportItemDescriptor.decodeBytesPerPixel + ExportItemDescriptor.fullFloatDecodeExtraBytesPerPixel  // ADR-111
                #expect(estimate.residentBytes == width * height * (decode + 16), "\(width)x\(height) \(depth)-bit")
                #expect(estimate.scratchBytes == width * 512 * 16)
            }
        }
    }
}
