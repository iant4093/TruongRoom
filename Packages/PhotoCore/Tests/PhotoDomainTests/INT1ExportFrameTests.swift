import Foundation
import PhotoDomain
import Testing

/// Tests/Fixtures/export-geometry-stage/manifest.json (make_int1_fixtures.py, from the composed
/// independent reference export_geometry_stage_reference.py: s16_oracle + output_stage_reference
/// + watermark_reference). The domain tests read the sizes and placements; the imaging tests
/// (PhotoImagingTests/INT1ExportGeometryStageTests) read the pixels.
struct INT1StageManifest: Decodable {
    struct Resize: Decodable {
        let mode: String
        let a: Int?
        let b: Int?
        let unit: String
        let dontEnlarge: Bool
        let ppi: Int

        var settings: ExportResizeSettings {
            ExportResizeSettings(mode: ExportResizeMode(rawValue: mode) ?? .none, a: a.map { Decimal($0) }, b: b.map { Decimal($0) },
                                 unit: ExportResizeUnit(rawValue: unit) ?? .px, dontEnlarge: dontEnlarge, ppi: ppi)
        }
    }

    struct Sharpening: Decodable {
        let medium: String
        let amount: String

        var settings: ExportSharpeningSettings {
            ExportSharpeningSettings(medium: ExportSharpeningMedium(rawValue: medium) ?? .none,
                                     amount: ExportSharpeningAmount(rawValue: amount) ?? .standard)
        }
    }

    struct Settings: Decodable {
        let resize: Resize
        let sharpening: Sharpening
    }

    struct ImageReference: Decodable {
        let sha256: String
        let width: Int
        let height: Int
    }

    struct Spec: Decodable {
        let image: ImageReference
        let sizePermille: Int
        let opacity: Int
        let anchor: String
        let insetXPermille: Int
        let insetYPermille: Int
        let rotation: Int

        var spec: WatermarkSpec {
            WatermarkSpec(kind: .image, image: WatermarkImageReference(sha256: image.sha256, width: image.width, height: image.height, format: .png),
                          sizePermille: sizePermille, opacity: opacity, anchor: WatermarkAnchor(rawValue: anchor) ?? .bottomRight,
                          insetXPermille: insetXPermille, insetYPermille: insetYPermille, rotation: rotation)
        }
    }

    struct Watermark: Decodable {
        let file: String
        let spec: Spec
        let rect: [Int]
        let markSize: [Int]
    }

    struct Case: Decodable {
        let name: String
        let file: String
        let crop: S16CropParams
        let perspective: S16bPerspectiveParams?
        let settings: Settings
        let watermark: Watermark?
        let frame: [Int]
        let output: [Int]
        let operators: [String]
        let tileInvariance: String
        let opaque: Bool

        var values: DevelopValues {
            get throws { DevelopValues(crop: try crop.values, perspective: try perspective?.values ?? .identity) }
        }
    }

    struct Source: Decodable {
        let file: String
        let width: Int
        let height: Int
    }

    struct Tolerance: Decodable {
        let maxAbs: Int
        let meanAbs: Double
        let bias: Double
    }

    let source: Source
    let tolerance: Tolerance
    let cases: [Case]

    static var folder: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Tests/Fixtures/export-geometry-stage", directoryHint: .isDirectory)
    }

    static func load() throws -> INT1StageManifest {
        try JSONDecoder().decode(INT1StageManifest.self, from: Data(contentsOf: folder.appending(path: "manifest.json")))
    }
}

/// INT-1 domain half: the export's output stage takes the full graph output after geometry, so
/// every size rule is of the cropped frame (`ExportFrame`): the resize targets (Lightroom: the
/// dimensions refer to the cropped image), the watermark placement on the final output, the
/// item descriptor and its memory estimate.
@Suite("INT-1 export frame: sizes after geometry, descriptor and estimate")
struct INT1ExportFrameTests {
    static func resize(_ mode: ExportResizeMode, _ a: Int? = nil, _ b: Int? = nil, dontEnlarge: Bool = true) -> ExportResizeSettings {
        ExportResizeSettings(mode: mode, a: a.map { Decimal($0) }, b: b.map { Decimal($0) }, unit: .px, dontEnlarge: dontEnlarge, ppi: 240)
    }

    @Test("ExportFrame: the oriented size without a geometry node; the output frame O with one (crop, angle, quarter turns, flip, perspective); unknown sizes unchanged")
    func frameSizes() throws {
        #expect(ExportFrame.size(DevelopValues.identity, orientedWidth: 6960, orientedHeight: 4640) == OutputPixelSize(width: 6960, height: 4640))
        #expect(!ExportFrame.hasGeometry(.identity))
        let crop = try CropValues(left: 50_000, top: 100_000, right: 950_000, bottom: 900_000, angleHundredths: 350, aspect: .free,
                                  dihedral: DihedralTransform(quarterTurns: 1, flipH: false), constrain: false)
        let values = DevelopValues(crop: crop)
        let plan = GeometryPlan(crop: crop, sourceWidth: 6960, sourceHeight: 4640)
        #expect(ExportFrame.hasGeometry(values))
        #expect(ExportFrame.size(values, orientedWidth: 6960, orientedHeight: 4640) == OutputPixelSize(width: plan.outputWidth, height: plan.outputHeight))
        #expect(plan.outputWidth == 3712 && plan.outputHeight == 6264, "a quarter turn exchanges the cropped sides (0.9 × 6960 = 6264, 0.8 × 4640 = 3712)")
        let perspective = DevelopValues(perspective: try PerspectiveValues(vertical: -20))
        #expect(ExportFrame.hasGeometry(perspective) && ExportFrame.size(perspective, orientedWidth: 6960, orientedHeight: 4640).pixels == 6960 * 4640,
                "a perspective alone keeps the frame's size (the frame is the crop's)")
        #expect(ExportFrame.size(values, orientedWidth: 0, orientedHeight: 0) == OutputPixelSize(width: 0, height: 0))
        #expect(ExportFrame.size(nil as DevelopRecipe?, orientedWidth: 10, orientedHeight: 20) == OutputPixelSize(width: 10, height: 20))
    }

    @Test("The independent oracle's frames and output sizes: ExportFrame and the resize rule on the frame equal s16_oracle + export_output_size for every INT-1 case")
    func oracleSizes() throws {
        let manifest = try INT1StageManifest.load()
        #expect(manifest.cases.count == 5)
        for item in manifest.cases {
            let frame = ExportFrame.size(try item.values, orientedWidth: manifest.source.width, orientedHeight: manifest.source.height)
            #expect([frame.width, frame.height] == item.frame, "\(item.name): frame")
            let output = try item.settings.resize.settings.outputSize(sourceWidth: frame.width, sourceHeight: frame.height).get()
            #expect([output.width, output.height] == item.output, "\(item.name): the size rule applies to the cropped frame")
            let plan = OutputStagePlan(sourceSize: frame, outputSize: output, sharpening: item.settings.sharpening.settings.parameters,
                                       watermark: item.watermark != nil)
            #expect(plan.operators == item.operators, "\(item.name): operators")
            if let watermark = item.watermark {
                // The mark is placed relative to the final output frame (after crop and resize).
                let placement = try #require(WatermarkGeometry.imagePlacement(watermark.spec.spec, outputSize: output))
                #expect(placement.rect.array == watermark.rect, "\(item.name): the mark's box on the final output")
            }
        }
    }

    @Test("Lightroom's rule: long edge 2048 of a cropped, straightened R7 frame is 2048 on the crop's long side; a turned crop's long side is its height; Don't enlarge keeps a small crop")
    func lightroomSizeRule() throws {
        let crop = try CropValues(left: 50_000, top: 50_000, right: 950_000, bottom: 950_000, angleHundredths: 350, aspect: .free,
                                  dihedral: .identity, constrain: false)
        let settings = ExportSettings.tiff16Default.with(resize: Self.resize(.longEdge, 2048))
        let frame = ExportFrame.size(DevelopValues(crop: crop), orientedWidth: 6960, orientedHeight: 4640)
        #expect(frame == OutputPixelSize(width: 6264, height: 4176))
        let plan = try settings.outputStagePlan(sourceWidth: frame.width, sourceHeight: frame.height).get()
        #expect(plan.sourceSize == frame && plan.outputSize == OutputPixelSize(width: 2048, height: 1365), "6264 × 4176 → 2048 × 1365")
        let turned = try CropValues(left: 50_000, top: 50_000, right: 950_000, bottom: 950_000, angleHundredths: 350, aspect: .free,
                                    dihedral: DihedralTransform(quarterTurns: 1, flipH: false), constrain: false)
        let turnedFrame = ExportFrame.size(DevelopValues(crop: turned), orientedWidth: 6960, orientedHeight: 4640)
        let turnedPlan = try settings.outputStagePlan(sourceWidth: turnedFrame.width, sourceHeight: turnedFrame.height).get()
        #expect(turnedPlan.outputSize == OutputPixelSize(width: 1365, height: 2048))
        let small = try CropValues(left: 400_000, top: 400_000, right: 600_000, bottom: 600_000, angleHundredths: 0, aspect: .free,
                                   dihedral: .identity, constrain: false)
        let smallFrame = ExportFrame.size(DevelopValues(crop: small), orientedWidth: 6960, orientedHeight: 4640)
        let kept = try settings.outputStagePlan(sourceWidth: smallFrame.width, sourceHeight: smallFrame.height).get()
        #expect(smallFrame == OutputPixelSize(width: 1392, height: 928) && kept.outputSize == smallFrame && !kept.resizes,
                "Don't enlarge: a 1392 × 928 crop is not enlarged to 2048 (the uncropped 6960 px would have been reduced)")
    }

    @Test("Descriptor: the item's output size and stage start from the geometry frame; without one every figure is S21b's")
    func descriptor() throws {
        let job = JobID()
        let settings = ExportSettings.tiff16Default.with(resize: Self.resize(.longEdge, 2048))
            .with(sharpening: ExportSharpeningSettings(medium: .screen, amount: .standard))
        let frame = OutputPixelSize(width: 6264, height: 4176)
        let cropped = ExportItemDescriptor(jobID: job, itemID: 0, attempt: 1, width: 6960, height: 4640, settings: settings, encoderIdentity: "t",
                                           encoderResidentBytes: 0, outputEstimateBytes: 1, geometryFrame: frame)
        #expect(cropped.outputWidth == 2048 && cropped.outputHeight == 1365 && cropped.renderPath == .wholeFrame && cropped.geometryFrame == frame)
        let plain = ExportItemDescriptor(jobID: job, itemID: 0, attempt: 1, width: 6960, height: 4640, settings: settings, encoderIdentity: "t",
                                         encoderResidentBytes: 0, outputEstimateBytes: 1)
        let s21bPlan = try settings.outputStagePlan(sourceWidth: 6960, sourceHeight: 4640).get()
        #expect(plain.geometryFrame == nil && plain.outputWidth == 2048 && plain.outputHeight == 1365)
        #expect(plain.estimate == ExportItemDescriptor.estimate(width: 6960, height: 4640, bitDepth: 16, encoderResidentBytes: 0,
                                                                outputEstimateBytes: 1, outputStage: s21bPlan), "no geometry: S21b's figures")
        // A crop without a size change: the output is the frame (no stage, the S16 path).
        let unresized = ExportItemDescriptor(jobID: job, itemID: 0, attempt: 1, width: 6960, height: 4640, settings: .tiff16Default,
                                             encoderIdentity: "t", encoderResidentBytes: 0, outputEstimateBytes: 1, geometryFrame: frame)
        #expect(unresized.outputWidth == 6264 && unresized.outputHeight == 4176)
        // A size the rule refuses for the frame refuses the render path (never a smaller output).
        let refused = ExportItemDescriptor(jobID: job, itemID: 0, attempt: 1, width: 6960, height: 4640,
                                           settings: .tiff16Default.with(resize: Self.resize(.percent, 400, dontEnlarge: false)),
                                           encoderIdentity: "t", encoderResidentBytes: 0, outputEstimateBytes: 1, geometryFrame: frame)
        #expect(refused.renderPath == .refused)
    }

    @Test("Estimate (seed; phase 2 measures): an R7 frame cropped and straightened, long edge 2048, Screen sharpening, a text mark at 16 bits: the provider phase (full float, 3.75 GB) stays the peak; the graph phase is surface + intermediate (2048 × frame height) + one frame band + the local operators' source bands + the tile intermediates")
    func r7Estimate() throws {
        let settings = ExportSettings.tiff16Default.with(resize: Self.resize(.longEdge, 2048))
            .with(sharpening: ExportSharpeningSettings(medium: .screen, amount: .standard))
        let frame = OutputPixelSize(width: 6264, height: 4176)
        let plan = try settings.outputStagePlan(sourceWidth: frame.width, sourceHeight: frame.height).get()
        let marked = OutputStagePlan(sourceSize: plan.sourceSize, outputSize: plan.outputSize, sharpening: plan.sharpening, watermark: true)
        let estimate = ExportItemDescriptor.estimate(width: 6960, height: 4640, bitDepth: 16, encoderResidentBytes: 0, outputEstimateBytes: 1,
                                                     outputStage: marked, geometryFrame: frame)
        let pixels = 6960 * 4640
        // Batch B1-G: on this base a 16-bit output renders at full float (ADR-079: +28 B per pixel on the
        // decode transient) and the operators of batches A to C have their seed bands (B1-D), which
        // stay source bands with a geometry node. INT-1 adds the frame band and the tile intermediates.
        let decode = ExportItemDescriptor.decodeBytesPerPixel + ExportItemDescriptor.fullFloatDecodeExtraBytesPerPixel
        let provider = pixels * decode + pixels * 16
        let localBands = ExportItemDescriptor.localOperatorSeedBands * 6960 * 512 * 16
        let graph = pixels * 16 + 2048 * 4176 * 16 + 6264 * 512 * 16 + localBands + ExportItemDescriptor.geometryTileIntermediateBytes
        #expect(provider == 3_746_150_400 && graph == 950_075_904, "provider \(provider), graph \(graph)")
        #expect(estimate.residentBytes == provider, "the provider phase dominates: the seed for a 16-bit R7 item is 3.75 GB (3.49 GiB) plus the process")
        #expect(estimate.scratchBytes == 6264 * 512 * 16)
        // ADR-111: the same item at 8 bits renders at full float too, so its provider phase is the 16-bit item's
        // (3.75 GB) and still the peak (before ADR-111: half float, 2.84 GB).
        let eight = ExportItemDescriptor.estimate(width: 6960, height: 4640, bitDepth: 8, encoderResidentBytes: 0, outputEstimateBytes: 1,
                                                  outputStage: marked, geometryFrame: frame)
        #expect(eight.residentBytes == provider && eight.residentBytes == 3_746_150_400)
        // A crop never lowers the local operators' seed: the same stage without a geometry node has the
        // same source bands (and no tile intermediates).
        let uncropped = try settings.outputStagePlan(sourceWidth: 6960, sourceHeight: 4640).get()
        #expect(ExportItemDescriptor.estimate(width: 6960, height: 4640, bitDepth: 16, encoderResidentBytes: 0, outputEstimateBytes: 1,
                                              outputStage: uncropped).residentBytes == provider)
        // Worst combined case: a crop with sharpening only (no resize): the intermediate is the
        // frame-size output surface; still below the provider phase.
        let sharpenOnly = try ExportSettings.tiff16Default.with(sharpening: ExportSharpeningSettings(medium: .matte, amount: .high))
            .outputStagePlan(sourceWidth: frame.width, sourceHeight: frame.height).get()
        let worst = ExportItemDescriptor.estimate(width: 6960, height: 4640, bitDepth: 16, encoderResidentBytes: 0, outputEstimateBytes: 1,
                                                  outputStage: sharpenOnly, geometryFrame: frame)
        let worstGraph = pixels * 16 + frame.pixels * 16 + 6264 * 512 * 16 + localBands + ExportItemDescriptor.geometryTileIntermediateBytes
        #expect(worstGraph < provider && worst.residentBytes == provider)
        // The S16 path (geometry, no stage): raster, encode and verify are of the frame.
        let s16 = ExportItemDescriptor.estimate(width: 6960, height: 4640, bitDepth: 16, encoderResidentBytes: 0, outputEstimateBytes: 1,
                                                geometryFrame: frame)
        #expect(s16.scratchBytes == 6264 * 512 * 16 && s16.residentBytes == provider)
        #expect(ExportItemDescriptor.estimate(width: 6960, height: 4640, bitDepth: 16, encoderResidentBytes: 0, outputEstimateBytes: 1).scratchBytes
                == 6960 * 512 * 16, "without geometry the S06 figures are unchanged")
    }
}
