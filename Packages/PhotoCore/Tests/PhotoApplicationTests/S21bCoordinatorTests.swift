import Foundation
import Testing
import PhotoApplication
import PhotoContracts
import PhotoDomain

/// ExportCoordinator with the S21b settings, over the S06 in-memory fakes: the frozen size and
/// sharpening choices reach the render; the file, the row and the provenance carry the output
/// size, the operators, the rendered size and the resolution; the encoder is asked to estimate the
/// output size; a size that cannot be applied fails the item with its reason and writes no file;
/// the preflight shows each row's output size and blocks a refused one.
@Suite("S21b export coordinator (fakes): resize and output sharpening", .serialized)
struct S21bCoordinatorTests {
    typealias Harness = S06CoordinatorTests.Harness

    static func resize(_ mode: ExportResizeMode, _ a: Decimal? = nil, _ b: Decimal? = nil, dontEnlarge: Bool = true, ppi: Int = 240)
        -> ExportResizeSettings {
        ExportResizeSettings(mode: mode, a: a, b: b, unit: .px, dontEnlarge: dontEnlarge, ppi: ppi)
    }

    @Test("A resized, sharpened job: the render gets the frozen choices; the file and the row have the output size; the provenance records operators, rendered size, ppi and the stage's time")
    func resizedAndSharpened() async throws {
        let h = Harness(formats: ExportFormat.allCases)
        try await h.open()
        let photo = try h.photo(0, hundredths: 20)
        let sharpening = ExportSharpeningSettings(medium: .screen, amount: .high)
        let settings = ExportSettings(format: .jpeg).with(resize: Self.resize(.longEdge, 32, ppi: 300)).with(sharpening: sharpening)
        let job = try await h.queue([photo], settings: settings).jobID
        try await h.settle(job)
        let item = try #require(h.memory.items(job).first)
        #expect(item.state == .succeeded, "\(item.outcomeCode ?? "")")
        #expect(item.outputWidth == 32 && item.outputHeight == 24, "64 × 48 at long edge 32")

        let request = try #require(h.renderer.state.withLock { $0.requests.first })
        #expect(request.resize == settings.resize && request.sharpening == sharpening)
        let data = try #require(h.destination.data("/dest/\(item.outputName)"))
        #expect(String(decoding: data.prefix { $0 != 0x0A }, as: UTF8.self) == "FAKE jpeg 32x24 8")
        #expect(h.encoderLog.estimates.last == OutputPixelSize(width: 32, height: 24), "the encoder estimates the output size")

        let provenance = try S21aCoordinatorTests.provenance(h, item: item.itemID)
        #expect(provenance["outputOperators"] as? [String] == ["OP-RESIZE-1/V1", "OP-OUTPUT-SHARPEN-1"])
        #expect(provenance["sourceSize"] as? [Int] == [64, 48] && provenance["ppi"] as? Int == 300)
        let stages = try #require(provenance["stageMilliseconds"] as? [String: Int])
        #expect(stages["transform"] != nil && stages["provider"] != nil && stages["encode"] != nil)
        // The frozen intent carries the choices (a later change of the panel cannot reach this job).
        let recorded = try #require(h.memory.state.withLock { state in state.commands.values.first { $0.first == UInt8(ascii: "{") } })
        let intent = try JSONDecoder().decode(ExportJobIntent.self, from: recorded)
        #expect(intent.settings == settings && intent.settings.resize.ppi == 300)
        #expect(try CanonicalJSON.encode(intent) == recorded, "decode then encode is byte-identical")
    }

    @Test("Original size without sharpening: no output operators and no rendered size in the provenance; the resolution is still recorded (240 ppi by default)")
    func identityProvenance() async throws {
        let h = Harness(formats: ExportFormat.allCases)
        try await h.open()
        let photo = try h.photo(1)
        let job = try await h.queue([photo], settings: ExportSettings(format: .tiff)).jobID
        try await h.settle(job)
        let item = try #require(h.memory.items(job).first)
        #expect(item.state == .succeeded && item.outputWidth == 64 && item.outputHeight == 48)
        let provenance = try S21aCoordinatorTests.provenance(h, item: item.itemID)
        #expect(provenance["outputOperators"] == nil && provenance["sourceSize"] == nil && provenance["ppi"] as? Int == 240)
    }

    @Test("Don't enlarge: a photo smaller than the target keeps its size and takes the identity path; with Enlarge it is resized up to 4×")
    func dontEnlarge() async throws {
        let h = Harness(formats: ExportFormat.allCases)
        try await h.open()
        let photo = try h.photo(2)
        let kept = try await h.queue([photo], settings: ExportSettings(format: .jpeg).with(resize: Self.resize(.longEdge, 128))).jobID
        try await h.settle(kept)
        let keptItem = try #require(h.memory.items(kept).first)
        #expect(keptItem.state == .succeeded && keptItem.outputWidth == 64 && keptItem.outputHeight == 48)
        #expect(try S21aCoordinatorTests.provenance(h, item: keptItem.itemID)["outputOperators"] == nil)

        let enlarged = try await h.queue([photo], settings: ExportSettings(format: .png).with(resize: Self.resize(.longEdge, 128, dontEnlarge: false))).jobID
        try await h.settle(enlarged)
        let enlargedItem = try #require(h.memory.items(enlarged).first)
        #expect(enlargedItem.state == .succeeded && enlargedItem.outputWidth == 128 && enlargedItem.outputHeight == 96)
    }

    @Test("A size that cannot be applied (enlarging over 4×) fails the item with resourceUnavailable and its reason, renders nothing and leaves no file; other photos of the job still export")
    func refusedSize() async throws {
        let h = Harness(formats: ExportFormat.allCases)
        try await h.open()
        let small = try h.photo(3)                               // 64 × 48: 1000 px is over 4×
        let large = try h.photo(4, width: 640, height: 480)      // 640 × 480: 1000 px is within 4×
        let settings = ExportSettings(format: .jpeg).with(resize: Self.resize(.longEdge, 1000, dontEnlarge: false))
        let job = try await h.queue([small, large], settings: settings).jobID
        try await h.settle(job)
        let items = h.memory.items(job)
        #expect(items.count == 2)
        let refused = try #require(items.first { $0.variantID == small.variant })
        #expect(refused.state == .failed && refused.outcomeCode == PhotoErrorCode.resourceUnavailable.rawValue)
        #expect(refused.outcomeDetail?.contains("4×") == true, "\(refused.outcomeDetail ?? "")")
        let exported = try #require(items.first { $0.variantID == large.variant })
        #expect(exported.state == .succeeded && exported.outputWidth == 1000 && exported.outputHeight == 750)
        #expect(h.finals == ["IMG_4.jpg"] && h.destination.temporaries.isEmpty)
        #expect(h.renderer.renders == 1, "the refused photo was never rendered")
    }

    @Test("Invalid size settings are refused at enqueue (invalidInput naming resize.<field>); nothing is recorded")
    func invalidSizeIsRefusedAtEnqueue() async throws {
        let h = Harness(formats: ExportFormat.allCases)
        try await h.open()
        let photo = try h.photo(5)
        let invalid = ExportSettings(format: .jpeg, bitDepth: 8, colorSpace: .srgb, qualityPercent: 90, lossless: false, effort: nil,
                                     tiffCompression: nil, resize: Self.resize(.widthHeight, 1920))
        do {
            _ = try await h.queue([photo], settings: invalid)
            Issue.record("a width & height choice without a height must be refused")
        } catch let error as PhotoError {
            #expect(error.code == .invalidInput && error.safeDiagnostic.contains("resize.b"), "\(error.safeDiagnostic)")
        }
        #expect(h.memory.state.withLock { $0.jobs.isEmpty } && h.renderer.renders == 0)
    }

    @Test("Preflight: each row shows the output size and an estimate for that size; a refused size blocks its row with the reason and Queue Export says so")
    func preflight() async throws {
        let h = Harness(formats: ExportFormat.allCases)
        try await h.open()
        let small = try h.photo(6)
        let large = try h.photo(7, width: 6960, height: 4640)
        var draft = ExportDraft()
        draft.replace(with: [small.variant, large.variant])

        let down = ExportSettings(format: .jpeg).with(resize: Self.resize(.longEdge, 2048))
        let report = await h.coordinator.preflight(draft: draft, settings: down, destination: nil, unsaved: [])
        let smallRow = try #require(report.rows.first { $0.variantID == small.variant })
        let largeRow = try #require(report.rows.first { $0.variantID == large.variant })
        #expect(smallRow.outputWidth == 64 && smallRow.outputHeight == 48, "Don't enlarge keeps the small photo")
        #expect(largeRow.orientedWidth == 6960 && largeRow.outputWidth == 2048 && largeRow.outputHeight == 1365)
        #expect(largeRow.estimatedBytes == ExportItemDescriptor.outputEstimateBytes(width: 2048, height: 1365, settings: down))
        #expect(report.issues.isEmpty)

        let up = ExportSettings(format: .jpeg).with(resize: Self.resize(.percent, 400, dontEnlarge: false))
        let blocked = await h.coordinator.preflight(draft: draft, settings: up, destination: nil, unsaved: [])
        let refusedRow = try #require(blocked.rows.first { $0.variantID == large.variant })
        #expect(refusedRow.status == .resizeRefused(ResizeRefusal.sideOverLimit.message) && refusedRow.status.isBlocking)
        #expect(refusedRow.status.word == "resizeRefused" && refusedRow.status.errorCode == .resourceUnavailable)
        #expect(refusedRow.outputWidth == 6960, "a refused row shows its own size, not a guessed one")
        #expect(blocked.rows.first { $0.variantID == small.variant }?.outputWidth == 256)
        #expect(blocked.issues.count == 1 && blocked.queueBlockReason(hasDestination: true)?.contains("cannot be exported") == true)
    }
}
