import CoreImage
import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// ADR-079 (user decisions 2026-10-03): the export provider render's working format is chosen
/// from the output's bit depth alone (above 8 bits → float32), and one export item is admitted
/// against its own 5 GiB budget while every other path keeps 3 GiB.
@Suite("S06 export precision and memory budget (ADR-079)", .serialized)
struct S06PrecisionAndBudgetTests {
    static func engine() throws -> DevelopRenderEngine {
        try DevelopRenderEngine(configuration: DevelopRenderEngine.Configuration(kernelLibraryURL: photoImagingMetallib),
                                digester: TestDigester(), diskCache: nil)
    }

    @Test("ADR-111: every export's provider context is float32 (RGBAf) at every output depth; Develop keeps half float",
          .enabled(if: photoImagingMetallib != nil))
    func providerContextByDepth() throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        for (bits, format) in [(8, CIFormat.RGBAf), (10, .RGBAf), (12, .RGBAf), (16, .RGBAf)] {
            let precision = ExportRenderPrecision(outputBitDepth: bits)
            #expect(MetalRenderContext.providerWorkingFormat(precision) == format, "\(bits) bits")
            #expect(engine.context.makeEphemeralProviderContext(precision: precision).workingFormat == format, "\(bits) bits: the context itself")
        }
        // Develop (and every non-export caller) keeps half float.
        #expect(engine.context.makeEphemeralProviderContext().workingFormat == .RGBAh)
        for format in ExportFormat.allCases {
            #expect(MetalRenderContext.providerWorkingFormat(ExportRenderPrecision(outputBitDepth: format.defaultBitDepth))
                        == .RGBAf, "\(format)")
        }
    }

    @Test("ADR-079: export admission uses the 5 GiB export budget, not the 3 GiB editing budget; an estimate over it is refused",
          .enabled(if: photoImagingMetallib != nil))
    func exportAdmissionBudget() throws {
        #expect(DevelopRenderEngine.Configuration(kernelLibraryURL: nil).exportMemoryBudgetBytes == ExportLimits.exportMemoryBudgetBytes)
        #expect(DevelopRenderEngine.Configuration(kernelLibraryURL: nil).memoryBudgetBytes == 8 << 30, "ADR-106: editing 8 GiB")
        let small = ExportItemDescriptor(jobID: JobID(), itemID: 0, attempt: 0, width: 640, height: 480, format: .tiff,
                                         encoderIdentity: "t", encoderResidentBytes: 0, outputEstimateBytes: 0)
        let need = small.estimate.residentBytes + small.estimate.scratchBytes

        // The editing budget far below this process's footprint does not affect export admission.
        var configuration = DevelopRenderEngine.Configuration(kernelLibraryURL: photoImagingMetallib)
        configuration.memoryBudgetBytes = 1 << 20
        let engine = try DevelopRenderEngine(configuration: configuration, digester: TestDigester(), diskCache: nil)
        defer { engine.shutdown() }
        #expect(MetalRenderContext.physicalFootprint() + need <= ExportLimits.exportMemoryBudgetBytes, "precondition: this test process is small")
        #expect(engine.admitExport(small) == .admitted)
        engine.endExportAdmission()

        // An export budget below the item's own estimate refuses it with a reason.
        var tight = DevelopRenderEngine.Configuration(kernelLibraryURL: photoImagingMetallib)
        tight.exportMemoryBudgetBytes = need
        let tightEngine = try DevelopRenderEngine(configuration: tight, digester: TestDigester(), diskCache: nil)
        defer { tightEngine.shutdown() }
        guard case .refused(let error) = tightEngine.admitExport(small) else {
            Issue.record("an estimate at the export budget is refused")
            return
        }
        #expect(error.code == .resourceUnavailable)
        // ADR-102: a whole-frame need at the budget falls back to the tiled path first; refused only
        // when that does not fit either, and the reason says so.
        #expect(error.safeDiagnostic.contains("exceeds the memory budget") || error.safeDiagnostic.contains("even in tiles"), "\(error.safeDiagnostic)")
    }

    @Test("F1: the need book replaces the seed per camera model and precision with the largest observed need plus 15 %")
    func needBook() {
        let book = ExportNeedBook()
        // G2 (S07 phase 2): an unseen model is admitted on the largest measured need, never less than the seed.
        #expect(book.need(model: "Canon EOS R50", precision: .fullFloat, pixels: 24_000_000, seed: 2_784_000_000) == 24_000_000 * (118 + 16),
                "unseen and unmeasured: the largest measurement of any body (118 B/px decode + the 16 B/px surface)")
        #expect(book.need(model: "Canon EOS R50", precision: .fullFloat, pixels: 24_000_000, seed: 4_000_000_000) == 4_000_000_000,
                "a larger seed is kept")
        book.record(peakAboveStart: 2_856_000_000, item: .init(model: "Canon EOS R50", precision: .fullFloat, pixels: 24_000_000)) // 119 B/px
        book.record(peakAboveStart: 2_400_000_000, item: .init(model: "Canon EOS R50", precision: .fullFloat, pixels: 24_000_000)) // smaller: kept max
        #expect(book.observedBytesPerPixel(model: "Canon EOS R50", precision: .fullFloat) == 119)
        #expect(book.need(model: "Canon EOS R50", precision: .fullFloat, pixels: 24_000_000, seed: 1) == 2_856_000_000 * 115 / 100)
        #expect(book.need(model: "Canon EOS R50", precision: .halfFloat, pixels: 24_000_000, seed: 7) == 24_000_000 * (106 + 16),
                "another precision is still unseen: its own largest measurement")
        #expect(book.need(model: "Canon EOS R7", precision: .fullFloat, pixels: 32_000_000, seed: 7) == 32_000_000 * (87 + 16) * 115 / 100,
                "another model is still unseen: the R7's measured maximum plus 15 %")
        #expect(book.need(model: nil, precision: .halfFloat, pixels: 10_000_000, seed: 7) == 10_000_000 * (106 + 16), "no model: unmeasured")
        book.record(peakAboveStart: 5, item: nil)
        book.record(peakAboveStart: 0, item: .init(model: "X", precision: .halfFloat, pixels: 10))
        #expect(book.observedBytesPerPixel(model: "X", precision: .halfFloat) == nil, "nothing rendered: nothing learned")
    }

    @Test("G2: the first item of every measured body is admitted on at least what that body was measured to need; nothing fits past the budget")
    func firstItemNeedNeverUndershoots() {
        // Decode transient per native pixel, the float surface apart (full float, half float):
        // Evidence/2026-10-03-S06/f1-fixes/f1-diagnosis.json. Model strings as their files report them.
        let measured: [(model: String, megapixels: Double, full: Int, half: Int)] = [
            ("Canon EOS R7", 32.3, 87, 67), ("ILCE-7CM2", 32.7, 70, 65), ("NIKON D7200", 24.0, 87, 79),
            ("PENTAX K-3 Mark III", 25.6, 111, 89), ("Canon EOS R10", 24.0, 110, 98), ("Canon EOS R50", 24.0, 118, 106),
        ]
        let book = ExportNeedBook()
        for body in measured {
            let pixels = Int(body.megapixels * 1_000_000)
            for (precision, decode, format) in [(ExportRenderPrecision.fullFloat, body.full, ExportFormat.tiff),
                                                // ADR-111: an 8-bit JPEG renders at full float too.
                                                (.fullFloat, body.full, .jpeg)] {
                let seed = ExportItemDescriptor.estimate(width: pixels / 4000, height: 4000, bitDepth: format.defaultBitDepth, encoderResidentBytes: 0,
                                                         outputEstimateBytes: 0)
                let admitted = book.need(model: body.model, precision: precision, pixels: pixels, seed: seed.residentBytes + seed.scratchBytes)
                let needed = pixels * (decode + ExportItemDescriptor.floatSurfaceBytesPerPixel)
                #expect(admitted >= needed, "\(body.model) \(precision.rawValue): admitted on \(admitted), measured \(needed)")
                #expect(admitted < ExportLimits.exportMemoryBudgetBytes, "\(body.model): the first item is not refused outright")
            }
        }
        // The largest whole-frame-qualified class (36 MP), unmeasured body, full float: still under the
        // budget (ADR-102: every such source takes the whole-frame path).
        #expect(ExportItemDescriptor.firstItemNeed(model: "Unknown", precision: .fullFloat, pixels: 36_000_000)
            < ExportLimits.exportMemoryBudgetBytes)
        // Before G2 the seed alone undershot: 72 + 28 + 16 = 116 B/px against the R50's 134 B/px.
        let old = ExportItemDescriptor.estimate(width: 6000, height: 4000, bitDepth: 16, encoderResidentBytes: 0, outputEstimateBytes: 0)
        #expect(old.residentBytes < 24_000_000 * (118 + 16))
    }

    @Test("F1: admission uses the observed need — a model that needed more than the budget allows now waits or is refused, never admitted on the seed",
          .enabled(if: photoImagingMetallib != nil))
    func admissionUsesObservedNeed() throws {
        // The mechanism at ADR-079's 5 GiB (ADR-106 raised the default to 12 GiB; same rule).
        var configuration = DevelopRenderEngine.Configuration(kernelLibraryURL: photoImagingMetallib)
        configuration.exportMemoryBudgetBytes = ExportLimits.performancePhaseExportBudgetBytes
        let engine = try DevelopRenderEngine(configuration: configuration, digester: TestDigester(), diskCache: nil)
        defer { engine.shutdown() }
        let item = ExportItemDescriptor(jobID: JobID(), itemID: 0, attempt: 0, width: 6000, height: 4000, format: .tiff, encoderIdentity: "t",
                                        encoderResidentBytes: 0, outputEstimateBytes: 0, cameraModel: "Model A")
        #expect(engine.admitExport(item) == .admitted, "the seed (2.8 GB) fits a small test process")
        engine.endExportAdmission()
        // The same model was observed to need 5,100 MiB for 24 MP: with any footprint over 20 MiB it no longer fits.
        engine.exportNeedBook.record(peakAboveStart: 5_100 << 20, item: .init(model: "Model A", precision: .fullFloat, pixels: 24_000_000))
        guard case .wait(_, let estimate) = engine.admitExport(item) else {
            Issue.record("an item whose observed need does not fit waits")
            return
        }
        #expect(abs(estimate - (5_100 << 20)) <= 1, "the margin would exceed the budget: the observed need itself is used")
        engine.endExportAdmission()
        // Another model is unaffected.
        let other = ExportItemDescriptor(jobID: JobID(), itemID: 1, attempt: 0, width: 6000, height: 4000, format: .tiff, encoderIdentity: "t",
                                         encoderResidentBytes: 0, outputEstimateBytes: 0, cameraModel: "Model B")
        #expect(engine.admitExport(other) == .admitted)
        engine.endExportAdmission()
        // An observed need at or over the budget is refused with a reason; the item never switches path
        // (ADR-102, B1-A review: the path depends on the descriptor only).
        engine.exportNeedBook.record(peakAboveStart: 6 << 30, item: .init(model: "Model A", precision: .fullFloat, pixels: 24_000_000))
        guard case .refused(let error) = engine.admitExport(item) else {
            Issue.record("an observed need over the budget is refused")
            return
        }
        #expect(error.code == .resourceUnavailable && error.safeDiagnostic.contains("in this session"))
        #expect(engine.exportPlan(item).path == .refused)
    }
}
