import CoreGraphics
import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// Batch B1-D integration of the export output stage (S21b, S21c) with the operators of batches A
/// to C, on real photos (explicit corpus only; nothing here runs without `--s03-corpus`):
/// - the stage renders the WHOLE graph: a recipe with Saturation −100 (S10 Presence) exported at
///   long edge 2048, with and without output sharpening, is neutral in every pixel, while the same
///   photo without that operation is not (S21b's own stage call applied Exposure only, so before
///   the integration fix a resized export of this recipe would have kept its colours);
/// - a cropped photo together with the stage exports (INT-1, batch B1-G; until then it was refused
///   per item): the stage reads the graph output after geometry, so the size rule is of the cropped
///   frame (Lightroom), output sharpening alone keeps the cropped size, and the whole graph still
///   runs (Saturation −100 stays neutral through crop, resize and sharpening).
/// Neither is the operator's reference (V162 and the geometry oracle are); both catch a stage that
/// drops operations.
@Suite("Batch B1-D real-photo output stage with the graph of batches A to C (explicit corpus only)", .serialized)
struct B1DIntegrationTests {
    static let enabled = S21bRealPhotoTests.enabled

    static func request(_ engine: DevelopRenderEngine, _ url: URL, recipe edit: (DevelopRecipe) throws -> DevelopRecipe,
                        settings: ExportSettings) async throws -> ExportRenderRequest {
        let handle = try S04OrientationAndRealPhotoTests.handle(url)
        let inspection = try await engine.inspectForExport(handle)
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: try ExposureValue(hundredths: 0))
        return ExportRenderRequest(source: handle, inspection: inspection, recipe: try edit(base), bitDepth: settings.rasterBitDepth,
                                   colorEncoding: settings.colorEncoding, resize: settings.resize, sharpening: settings.sharpening)
    }

    /// One export render: the packed RGB bytes (copied out so the lease can end), the size, the stage.
    static func render(_ engine: DevelopRenderEngine, _ request: ExportRenderRequest) async throws -> (bytes: Data, width: Int, height: Int, stage: OutputStagePlan?) {
        try await engine.withExportLease { lease -> (bytes: Data, width: Int, height: Int, stage: OutputStagePlan?) in
            let outcome = try lease.render(request) { _ in }
            let raster = outcome.raster
            return (Data(bytes: raster.bytes.baseAddress!, count: raster.byteCount), raster.width, raster.height, outcome.outputStage)
        }
    }

    /// The share of 8-bit RGB pixels whose channels differ by more than `codes`.
    static func colouredShare(_ bytes: Data, beyond codes: Int) -> Double {
        var coloured = 0
        let pixels = bytes.count / 3
        bytes.withUnsafeBytes { raw in
            let values = raw.bindMemory(to: UInt8.self)
            for pixel in 0..<pixels {
                let r = Int(values[pixel * 3]), g = Int(values[pixel * 3 + 1]), b = Int(values[pixel * 3 + 2])
                if max(r, g, b) - min(r, g, b) > codes { coloured += 1 }
            }
        }
        return pixels == 0 ? 0 : Double(coloured) / Double(pixels)
    }

    @Test("The output stage renders the whole graph: Saturation −100 exported at long edge 2048 (with and without output sharpening) is neutral in every pixel; the same photo without it is not",
          .enabled(if: enabled))
    func stageRendersEveryOperation() async throws {
        let engine = try S21bRealPhotoTests.engine()
        defer { engine.shutdown() }
        let url = try #require(S21bRealPhotoTests.files().first, "a landscape R7 frame")
        let resized = ExportSettings.jpegDefault.with(resize: S21bRealPhotoTests.resize(.longEdge, 2048))
        let sharpened = resized.with(sharpening: ExportSharpeningSettings(medium: .screen, amount: .high))
        let monochrome = try PresenceValues(saturation: -100)

        let colour = try await Self.render(engine, try await Self.request(engine, url, recipe: { $0 }, settings: resized))
        #expect(colour.stage != nil && max(colour.width, colour.height) == 2048)
        let colourShare = Self.colouredShare(colour.bytes, beyond: 8)
        #expect(colourShare > 0.01, "precondition: the photo has colour (\(colourShare))")

        for (label, settings) in [("resized", resized), ("resized and sharpened", sharpened)] {
            let request = try await Self.request(engine, url, recipe: { $0.with(presence: monochrome) }, settings: settings)
            let gray = try await Self.render(engine, request)
            #expect(gray.stage != nil && gray.width == colour.width && gray.height == colour.height, "\(label)")
            let share = Self.colouredShare(gray.bytes, beyond: 2)
            #expect(share == 0, "\(label): Saturation −100 reached the staged export (coloured share \(share))")
        }
    }

    @Test("A cropped photo with a resize, output sharpening or both exports through the stage on the cropped frame (INT-1): sizes follow the crop and the whole graph runs",
          .enabled(if: enabled))
    func cropWithTheStageExportsOnTheCroppedFrame() async throws {
        let engine = try S21bRealPhotoTests.engine()
        defer { engine.shutdown() }
        let url = try #require(S21bRealPhotoTests.files().first, "a landscape R7 frame")
        let crop = try CropValues(left: 100_000, top: 100_000, right: 900_000, bottom: 900_000, angleHundredths: 0, aspect: .free)
        let resized = ExportSettings.jpegDefault.with(resize: S21bRealPhotoTests.resize(.longEdge, 2048))
        let sharpened = ExportSettings.jpegDefault.with(sharpening: ExportSharpeningSettings(medium: .screen, amount: .standard))

        // The crop at its own size (geometry tiles, no stage) gives the frame every size rule works on.
        let cropped = try await Self.render(engine, try await Self.request(engine, url, recipe: { $0.with(crop: crop) }, settings: .jpegDefault))
        #expect(cropped.stage == nil && cropped.width > 0 && cropped.height > 0)
        let plain = try await Self.render(engine, try await Self.request(engine, url, recipe: { $0 }, settings: .jpegDefault))
        #expect(cropped.width < plain.width && cropped.height < plain.height, "the crop changed the output frame")
        let frame = OutputPixelSize(width: cropped.width, height: cropped.height)

        // Crop + resize: the stage starts from the cropped frame and the size rule is applied to it.
        let resizedCrop = try await Self.render(engine, try await Self.request(engine, url, recipe: { $0.with(crop: crop) }, settings: resized))
        let expected = try resized.resize.outputSize(sourceWidth: frame.width, sourceHeight: frame.height).get()
        #expect(resizedCrop.stage?.sourceSize == frame, "the stage reads the frame after geometry: \(String(describing: resizedCrop.stage))")
        #expect(resizedCrop.width == expected.width && resizedCrop.height == expected.height && max(resizedCrop.width, resizedCrop.height) == 2048,
                "long edge 2048 of the cropped frame: \(resizedCrop.width)x\(resizedCrop.height), expected \(expected)")

        // Crop + output sharpening alone: the stage runs and the cropped size is kept.
        let sharpenedCrop = try await Self.render(engine, try await Self.request(engine, url, recipe: { $0.with(crop: crop) }, settings: sharpened))
        #expect(sharpenedCrop.stage?.sourceSize == frame && sharpenedCrop.stage?.sharpening != nil)
        #expect(sharpenedCrop.width == frame.width && sharpenedCrop.height == frame.height)

        // The whole graph through geometry and the stage: Saturation −100, cropped, resized and sharpened, is neutral.
        let monochrome = try PresenceValues(saturation: -100)
        let both = resized.with(sharpening: ExportSharpeningSettings(medium: .screen, amount: .high))
        let gray = try await Self.render(engine, try await Self.request(
            engine, url, recipe: { $0.with(crop: crop).with(presence: monochrome) }, settings: both
        ))
        #expect(gray.stage != nil && gray.width == expected.width && gray.height == expected.height)
        let share = Self.colouredShare(gray.bytes, beyond: 2)
        #expect(share == 0, "Saturation −100 reached the cropped, staged export (coloured share \(share))")

        // The resize without the crop is unchanged: the whole oriented frame at long edge 2048.
        let uncropped = try await Self.render(engine, try await Self.request(engine, url, recipe: { $0 }, settings: resized))
        #expect(uncropped.stage != nil && max(uncropped.width, uncropped.height) == 2048)
        #expect(uncropped.stage?.sourceSize == OutputPixelSize(width: plain.width, height: plain.height))
    }
}
