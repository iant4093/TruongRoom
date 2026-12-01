import CoreGraphics
import CoreImage
import Foundation
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// G2 measurement (S06 re-check, done in S07 phase 2): the **first** export item of a camera model
/// in a launch is admitted on a need that covers what the item really needs, and its peak stays
/// inside the 5 GiB export budget (ADR-079 item 2).
///
/// HEAVY: runs only with `TR_S07_MEASURE=1` and the S03 corpus clones, one process per body
/// (`TR_S07_BODY=<camera model>`; a first item is "first in a launch", and Apple's decoder keeps
/// state per process), otherwise NOT RUN. For the body's highest-ISO file inside the export limit
/// (the decode transient grows with ISO, S06 review F1) and each output precision (16-bit TIFF =
/// full float, JPEG = half float) it records, on a new engine each time:
/// the general seed, the need the engine admits the first item on, the admission's answer, the
/// starting footprint, the need the engine then measured (its own 20 ms observer, peak above the
/// start) and the kernel's lifetime maximum. It asserts admitted ≥ measured and start + measured ≤ 5 GiB.
@Suite("S07 G2 measurement: the first export item of a camera model (heavy; TR_S07_MEASURE)", .serialized)
struct S07FirstItemMeasurementTests {
    static let body = ProcessInfo.processInfo.environment["TR_S07_BODY"].flatMap { $0.isEmpty ? nil : $0 }
    static let enabled = ProcessInfo.processInfo.environment["TR_S07_MEASURE"] == "1" && corpusFolder != nil && body != nil

    @Test("G2: first item per body — admitted need ≥ measured need; peak inside the export budget", .enabled(if: enabled))
    func firstItem() async throws {
        let model = try #require(Self.body)
        // The body's files inside the export limit, highest ISO first.
        let candidates = S04OrientationAndRealPhotoTests.corpusFiles(["highiso", "portrait", "r7", "user"]).compactMap { url -> (URL, Int)? in
            guard case .photo(let metadata) = ImageIOMetadataReader().readMetadata(at: url), metadata.model == model,
                  metadata.width * metadata.height <= 36_000_000 // the whole-frame class (ADR-102: larger sources tile)
            else { return nil }
            return (url, metadata.iso ?? 0)
        }.sorted { ($0.1, $0.0.lastPathComponent) > ($1.1, $1.0.lastPathComponent) }
        let (url, iso) = try #require(candidates.first, "no \(model) file inside the export limit in the corpus")
        let handle = try S04OrientationAndRealPhotoTests.handle(url)
        var rows: [[String: Any]] = []
        for format in [ExportFormat.tiff, .jpeg] {
            // A new engine: nothing observed yet for this model (the first item of a launch).
            let engine = try S06MeasurementTests.engine()
            defer { engine.shutdown() }
            let inspection = try await engine.inspectForExport(handle)
            let oriented = handle.orientation.orientedSize(width: handle.declaredWidth, height: handle.declaredHeight)
            let encoder: any ImageEncoder = format == .jpeg ? ImageIOJPEGEncoder() : ImageIOTIFF16Encoder()
            let settings = ExportSettings(format: format)
            let estimate = encoder.estimate(width: oriented.width, height: oriented.height, settings: settings)
            let descriptor = ExportItemDescriptor(
                jobID: JobID(), itemID: 0, attempt: 0, width: oriented.width, height: oriented.height, format: format,
                encoderIdentity: encoder.identity, encoderResidentBytes: estimate.residentBytes, outputEstimateBytes: estimate.outputBytes,
                cameraModel: handle.cameraModel
            )
            let pixels = oriented.width * oriented.height
            let seed = descriptor.estimate.residentBytes + descriptor.estimate.scratchBytes
            let need = engine.exportNeed(descriptor)
            #expect(!need.observed, "a new engine has not seen this model")
            let admission = engine.admitExport(descriptor)
            let start = MetalRenderContext.physicalFootprint()
            let recipe = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: try ExposureValue(hundredths: 0))
            let lifetime: Int = try await engine.withExportLease(for: descriptor) { lease -> Int in
                let outcome = try lease.render(ExportRenderRequest(source: handle, inspection: inspection, recipe: recipe, bitDepth: format.defaultBitDepth)) { _ in }
                let sink = CountingSink()
                _ = try encoder.encode(outcome.raster, metadata: .requiredOnly(software: "G2"), settings: settings, sink: .consumer(sink),
                                       isCancelled: { false })
                return lease.lifetimeMaximumFootprint
            }
            engine.endExportAdmission()
            let measured = engine.exportNeedBook.observedNeed(model: handle.cameraModel, precision: descriptor.renderPrecision, pixels: pixels) ?? -1
            rows.append([
                "model": model, "iso": iso, "megapixels": Double(pixels) / 1e6, "format": format.rawValue,
                "precision": descriptor.renderPrecision.rawValue, "seedNeedBytes": seed, "admittedNeedBytes": need.bytes,
                "admission": "\(admission)", "startFootprintBytes": start, "measuredNeedBytes": measured,
                "measuredBytesPerPixel": Double(measured) / Double(max(1, pixels)), "admittedBytesPerPixel": Double(need.bytes) / Double(max(1, pixels)),
                "seedCoversMeasured": seed >= measured, "admittedCoversMeasured": need.bytes >= measured,
                "peakBytes": start + measured, "kernelLifetimeMaxBytes": lifetime, "exportBudgetBytes": ExportLimits.exportMemoryBudgetBytes,
            ])
            #expect(measured > 0, "\(model) \(format.rawValue): the engine measured the item")
            #expect(need.bytes >= measured, "\(model) \(format.rawValue): admitted on \(need.bytes), needed \(measured)")
            #expect(start + measured <= ExportLimits.exportMemoryBudgetBytes, "\(model) \(format.rawValue): peak \(start + measured)")
            #expect(admission == .admitted, "\(model) \(format.rawValue): the first item fits a small test process")
        }
        let name = "G2-first-item-" + model.replacingOccurrences(of: " ", with: "-") + ".json"
        writeS06Evidence(name, [
            "rows": rows, "process": "one body per process (a first item is first in a launch)",
            "sampler": "the engine's own ExportPeakObserver (20 ms, peak above the item's starting footprint) and the kernel lifetime maximum",
            "note": "file identities are opaque; no names or paths",
        ])
    }
}
