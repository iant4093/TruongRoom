import Foundation
import Testing
import PhotoApplication
import PhotoContracts
import PhotoDomain

/// INT-1 application half, over the S06 in-memory fakes (whose renderer, like the real one, sizes
/// the output from the frame after the recipe's geometry node): a cropped photo with a resize,
/// output sharpening and a watermark exports (never refused); the item, the provenance, the
/// preflight row and the fan-out plan all carry the size of the **cropped** frame put through the
/// size rule (Lightroom: the dimensions refer to the cropped image).
@Suite("INT-1 export coordinator (fakes): sizes after geometry", .serialized)
struct INT1ExportFrameCoordinatorTests {
    typealias Harness = S06CoordinatorTests.Harness

    static func resize(_ mode: ExportResizeMode, _ a: Decimal? = nil, _ b: Decimal? = nil, dontEnlarge: Bool = true) -> ExportResizeSettings {
        ExportResizeSettings(mode: mode, a: a, b: b, unit: .px, dontEnlarge: dontEnlarge, ppi: 240)
    }

    /// 0.9 × 0.9 of the frame, straightened 3.5° (free aspect).
    static func crop(quarterTurns: Int = 0) throws -> CropValues {
        try CropValues(left: 50_000, top: 50_000, right: 950_000, bottom: 950_000, angleHundredths: 350, aspect: .free,
                       dihedral: DihedralTransform(quarterTurns: quarterTurns, flipH: false), constrain: false)
    }

    @Test("A cropped, straightened photo with long edge 2048, Screen sharpening and a text mark exports: 6264 × 4176 → 2048 × 1365; the provenance's rendered size is the cropped frame")
    func croppedResizedSharpenedWatermarked() async throws {
        let h = Harness(formats: ExportFormat.allCases, metadataReader: S21cCoordinatorTests.TokenMetadataReader())
        try await h.open()
        let photo = try h.photo(0, width: 6960, height: 4640, crop: try Self.crop())
        let mark = try S21cCoordinatorTests.reference(.defaultTextSpec)
        let settings = ExportSettings(format: .tiff).with(resize: Self.resize(.longEdge, 2048))
            .with(sharpening: ExportSharpeningSettings(medium: .screen, amount: .standard)).with(watermark: mark)
        let job = try await h.queue([photo], settings: settings).jobID
        try await h.settle(job)
        let item = try #require(h.memory.items(job).first)
        #expect(item.state == .succeeded, "never refused: \(item.outcomeDetail ?? "")")
        #expect(item.outputWidth == 2048 && item.outputHeight == 1365, "the size rule applies to the cropped frame")
        let request = try #require(h.renderer.state.withLock { $0.requests.first })
        let crop = try Self.crop()
        #expect(request.recipe.values.crop == crop && request.resize == settings.resize && request.watermark != nil)
        let provenance = try S21aCoordinatorTests.provenance(h, item: item.itemID)
        #expect(provenance["sourceSize"] as? [Int] == [6264, 4176], "the stage started from the cropped frame")
        #expect(provenance["outputOperators"] as? [String] == ["OP-RESIZE-1/V1", "OP-OUTPUT-SHARPEN-1", "OP-WATERMARK-1"])
        #expect(h.encoderLog.estimates.last == OutputPixelSize(width: 2048, height: 1365))
    }

    @Test("A quarter-turned crop at long edge 2048 is 1365 × 2048; a crop at original size is the frame (6264 × 4176)")
    func turnedAndUnresized() async throws {
        let h = Harness(formats: ExportFormat.allCases)
        try await h.open()
        let turned = try h.photo(1, width: 6960, height: 4640, crop: try Self.crop(quarterTurns: 1))
        let job = try await h.queue([turned], settings: ExportSettings(format: .jpeg).with(resize: Self.resize(.longEdge, 2048))).jobID
        try await h.settle(job)
        let item = try #require(h.memory.items(job).first)
        #expect(item.state == .succeeded && item.outputWidth == 1365 && item.outputHeight == 2048)

        let plain = try h.photo(2, width: 6960, height: 4640, crop: try Self.crop())
        let original = try await h.queue([plain], settings: ExportSettings(format: .jpeg)).jobID
        try await h.settle(original)
        let originalItem = try #require(h.memory.items(original).first)
        #expect(originalItem.state == .succeeded && originalItem.outputWidth == 6264 && originalItem.outputHeight == 4176)
        #expect(try S21aCoordinatorTests.provenance(h, item: originalItem.itemID)["outputOperators"] == nil, "no stage: the S16 path")
    }

    @Test("Preflight: a cropped row shows its frame and the output of the frame; Don't enlarge keeps a small crop; the fan-out plan uses the same frame")
    func preflightAndFanOut() async throws {
        let h = Harness(formats: ExportFormat.allCases)
        try await h.open()
        let cropped = try h.photo(3, width: 6960, height: 4640, crop: try Self.crop())
        let small = try h.photo(4, width: 6960, height: 4640,
                                crop: try CropValues(left: 400_000, top: 400_000, right: 600_000, bottom: 600_000, angleHundredths: 0,
                                                     aspect: .free, dihedral: .identity, constrain: false))
        var draft = ExportDraft()
        draft.replace(with: [cropped.variant, small.variant])
        let settings = ExportSettings(format: .jpeg).with(resize: Self.resize(.longEdge, 2048))
        let report = await h.coordinator.preflight(draft: draft, settings: settings, destination: nil, unsaved: [])
        let row = try #require(report.rows.first { $0.variantID == cropped.variant })
        #expect(row.orientedWidth == 6960 && row.frameWidth == 6264 && row.frameHeight == 4176)
        #expect(row.outputWidth == 2048 && row.outputHeight == 1365)
        #expect(row.estimatedBytes == ExportItemDescriptor.outputEstimateBytes(width: 2048, height: 1365, settings: settings))
        let smallRow = try #require(report.rows.first { $0.variantID == small.variant })
        #expect(smallRow.frameWidth == 1392 && smallRow.outputWidth == 1392 && smallRow.outputHeight == 928,
                "Don't enlarge is judged on the cropped frame")

        let targets = report.rows.map { row in
            ExportPlanTarget(variantID: row.variantID, sourceRootID: nil, relativePath: row.fileName, captureTime: nil, camera: nil,
                             orientedWidth: row.orientedWidth, orientedHeight: row.orientedHeight, status: .ready, removed: false,
                             frame: OutputPixelSize(width: row.frameWidth, height: row.frameHeight))
        }
        let config = ExportPlanConfig(preset: nil, settings: settings, destination: ExportDestinationSpec(mode: .chooseLater, folder: nil, subfolder: nil),
                                      naming: .standard, folder: nil)
        let outputs = FanOutPlanner.plan(targets: targets, configs: [config], grants: [:])
        #expect(outputs.map(\.outputWidth) == [2048, 1392] && outputs.map(\.outputHeight) == [1365, 928])
        let unframed = ExportPlanTarget(variantID: VariantID(), sourceRootID: nil, relativePath: "a.CR3", captureTime: nil, camera: nil,
                                        orientedWidth: 6960, orientedHeight: 4640, status: .ready, removed: false)
        #expect(unframed.frameWidth == 6960 && unframed.frameHeight == 4640, "without a frame the oriented size is the frame")
    }
}
