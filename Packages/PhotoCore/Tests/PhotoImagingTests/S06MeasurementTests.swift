import CoreGraphics
import CoreImage
import Foundation
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// The S06 phase-2 measurements M1, M2 and M4 (brief section 6.1). HEAVY: they run only with
/// `TR_S06_MEASURE=1` and the S03 corpus clones (`--s03-corpus`), one at a time under the heavy
/// lease, with the disk/memory watchdog; otherwise they are NOT RUN. They record evidence
/// (`TR_S06_EVIDENCE`) and assert only what the brief predeclares:
///
/// - **M1** whole-frame provider → float32 surface on 5 R7 (RAW and C-RAW) and 2 Tier B bodies of
///   ≥ 45 MP: time, footprint (an in-process 4 Hz sampler plus the kernel lifetime maximum; the
///   external 0.25 s sampler of the real-use runs stays the peak oracle), bytes per pixel; then the
///   whole export path (graph bands, quantize, JPEG and TIFF encode into a byte-counting sink).
/// - **M2** ImageIO JPEG/TIFF through a sequential `CGDataConsumer`: works? peak? (ENOSPC
///   surfacing is T10's `refusals`.)
/// - **M4** 512-row provider bands with 0, 32 and 128 rows of overlap against the whole frame
///   (CR3 decoder 8): max |Δ| and the fraction of samples differing. Seams are never accepted
///   silently (C6-3): only an exact (0) result would allow banded provider export.
@Suite("S06 measurements M1, M2, M4 (heavy; TR_S06_MEASURE)", .serialized)
struct S06MeasurementTests {
    static let enabled = ProcessInfo.processInfo.environment["TR_S06_MEASURE"] == "1" && corpusFolder != nil

    static func engine() throws -> DevelopRenderEngine {
        try DevelopRenderEngine(
            configuration: DevelopRenderEngine.Configuration(kernelLibraryURL: photoImagingMetallib),
            digester: TestDigester(), diskCache: nil
        )
    }

    /// Samples the physical footprint at 4 Hz while `body` runs; returns the maximum.
    static func sampled<T>(_ body: () throws -> T) rethrows -> (T, Int) {
        let peak = Protected(MetalRenderContext.physicalFootprint())
        let stop = Protected(false)
        let thread = Thread {
            while !stop.withLock({ $0 }) {
                let now = MetalRenderContext.physicalFootprint()
                peak.withLock { $0 = max($0, now) }
                Thread.sleep(forTimeInterval: 0.25)
            }
        }
        thread.start()
        defer { stop.withLock { $0 = true } }
        let result = try body()
        let now = MetalRenderContext.physicalFootprint()
        return (result, peak.withLock { max($0, now) })
    }

    static func r7AndLargeFiles(_ engine: DevelopRenderEngine) -> [URL] {
        let r7 = S04OrientationAndRealPhotoTests.corpusFiles(["user", "r7"]).filter {
            (try? S04OrientationAndRealPhotoTests.handle($0).cameraModel) == "Canon EOS R7"
        }
        // The two largest other bodies inside the export limit. (The first M1 run, 2026-10-03, used
        // two ≥ 45 MP files: a 45.4 MP D850 peaked at 4.70 GB, which set the 36 MP limit; such
        // files are refused now, so they can no longer be measured through the export path.)
        let large = S04OrientationAndRealPhotoTests.corpusFiles(["highiso", "portrait", "r7", "user"]).compactMap { url -> (URL, Int)? in
            guard let handle = try? S04OrientationAndRealPhotoTests.handle(url), handle.cameraModel != "Canon EOS R7" else { return nil }
            let pixels = handle.declaredWidth * handle.declaredHeight
            // The whole-frame measurement keeps to the 36 MP class (ADR-102: larger sources tile).
            return pixels <= 36_000_000 ? (url, pixels) : nil
        }.sorted { $0.1 > $1.1 }.map(\.0)
        return Array(r7.prefix(5)) + Array(large.prefix(2))
    }

    @Test("M1 + M2: whole-frame float32 provider render, banded graph, quantize and JPEG/TIFF encode through a byte consumer", .enabled(if: enabled))
    func m1WholeFrame() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        var rows: [[String: Any]] = []
        for url in Self.r7AndLargeFiles(engine) {
            let handle = try S04OrientationAndRealPhotoTests.handle(url)
            let inspection = try await engine.inspectForExport(handle)
            guard inspection.config != nil else { continue }
            let recipe = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: try ExposureValue(hundredths: 50))
            for format in [ExportFormat.jpeg, .tiff] { // S06's two formats (S21a measures the others in M21-1)
                let baseline = MetalRenderContext.physicalFootprint()
                let started = MetalRenderContext.now()
                let row: [String: Any] = try await engine.withExportLease { lease -> SendableRow in
                    let ((outcome, encodeMs, bytes), peak) = try Self.sampled { () -> (ExportRenderOutcome, Int, Int64) in
                        let outcome = try lease.render(ExportRenderRequest(source: handle, inspection: inspection, recipe: recipe, bitDepth: format.defaultBitDepth)) { _ in }
                        let sink = CountingSink()
                        let encoder: any ImageEncoder = format == .jpeg ? ImageIOJPEGEncoder() : ImageIOTIFF16Encoder()
                        let facts = try encoder.encode(outcome.raster, metadata: .requiredOnly(software: "M1"), settings: ExportSettings(format: format),
                                                       sink: .consumer(sink), isCancelled: { false })
                        return (outcome, facts.milliseconds, sink.bytesWritten)
                    }
                    let pixels = outcome.raster.width * outcome.raster.height
                    return SendableRow([
                        "file": url.lastPathComponent.hashValue & 0xFFFF, "camera": handle.cameraModel ?? "unknown", "format": format.rawValue,
                        "width": outcome.raster.width, "height": outcome.raster.height, "megapixels": Double(pixels) / 1e6,
                        "sizeClass": SourceSizeClass(pixels: pixels).rawValue, "decoder": outcome.decoderVersion,
                        "providerMs": outcome.providerMilliseconds, "graphMs": outcome.graphMilliseconds, "encodeMs": encodeMs, "bands": outcome.bands,
                        "outputBytes": bytes, "baselineFootprint": baseline, "sampledPeakFootprint": peak,
                        "peakDeltaBytesPerPixel": Double(peak - baseline) / Double(max(1, pixels)),
                        "footprintAfterProvider": outcome.footprintAfterProvider, "lifetimeMax": lease.lifetimeMaximumFootprint,
                    ])
                }.value
                var measured = row
                measured["wallSeconds"] = MetalRenderContext.now() - started
                rows.append(measured)
            }
        }
        writeS06Evidence("M1-M2-whole-frame.json", [
            "rows": rows, "sampler": "in-process 4 Hz phys_footprint + kernel lifetime max (the 0.25 s external sampler is the peak oracle)",
            "budgetBytes": ExportLimits.exportMemoryBudgetBytes, "note": "file identities are opaque; no names or paths",
        ])
        #expect(!rows.isEmpty, "M1 needs real R7 files")
    }

    /// M5 (review F1): consecutive 16-bit TIFF exports start every item from a flat footprint,
    /// stay inside the export budget, are admitted on an estimate that covers what they really
    /// need once the camera model has been seen, and leave the footprint under the editing budget
    /// when the job ends. Ten high-ISO R50 files (the largest measured decoder transient), then ten
    /// R7 files.
    @Test("M5 (F1): 10 consecutive high-ISO and 10 consecutive R7 16-bit TIFF exports — flat start footprint, peak inside the export budget, estimate ≥ need",
          .enabled(if: enabled))
    func m5ConsecutiveTIFFs() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        var evidence: [String: Any] = [:]
        for (label, model) in [("highISO-R50", "Canon EOS R50"), ("R7", "Canon EOS R7")] {
            let files = Array(S04OrientationAndRealPhotoTests.corpusFiles(["user", "r7", "highiso"]).filter {
                (try? S04OrientationAndRealPhotoTests.handle($0).cameraModel) == model
            }.prefix(10))
            #expect(files.count == 10, "\(label): 10 files are needed, found \(files.count)")
            var rows: [[String: Any]] = []
            for url in files {
                let handle = try S04OrientationAndRealPhotoTests.handle(url)
                let inspection = try await engine.inspectForExport(handle)
                let recipe = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: try ExposureValue(hundredths: 0))
                let oriented = handle.orientation.orientedSize(width: handle.declaredWidth, height: handle.declaredHeight)
                let encoder = ImageIOTIFF16Encoder()
                let estimate = encoder.estimate(width: oriented.width, height: oriented.height, settings: ExportSettings(format: .tiff))
                let descriptor = ExportItemDescriptor(
                    jobID: JobID(), itemID: Int64(rows.count), attempt: 0, width: oriented.width, height: oriented.height, format: .tiff,
                    encoderIdentity: encoder.identity, encoderResidentBytes: estimate.residentBytes, outputEstimateBytes: estimate.outputBytes,
                    cameraModel: handle.cameraModel
                )
                let seed = descriptor.estimate.residentBytes + descriptor.estimate.scratchBytes
                let admittedNeed = engine.exportNeedBook.need(model: handle.cameraModel, precision: .fullFloat,
                                                              pixels: oriented.width * oriented.height, seed: seed)
                #expect(engine.admitExport(descriptor) == .admitted, "\(label) item \(rows.count)")
                let start = MetalRenderContext.physicalFootprint()
                let peak: Int = try await engine.withExportLease { lease -> Int in
                    try Self.sampled { () -> Int in
                        let outcome = try lease.render(ExportRenderRequest(source: handle, inspection: inspection, recipe: recipe, bitDepth: 16)) { _ in }
                        let sink = CountingSink()
                        _ = try encoder.encode(outcome.raster, metadata: .requiredOnly(software: "M5"), settings: ExportSettings(format: .tiff),
                                               sink: .consumer(sink), isCancelled: { false })
                        return outcome.raster.width * outcome.raster.height
                    }.1
                }
                let after = MetalRenderContext.physicalFootprint()
                rows.append(["startFootprint": start, "sampledPeak": peak, "afterFootprint": after, "needAboveStart": peak - start,
                             "admittedNeed": admittedNeed, "seedNeed": seed])
            }
            engine.endExportAdmission()
            let afterJob = MetalRenderContext.physicalFootprint()
            let starts = rows.compactMap { $0["startFootprint"] as? Int }
            let peaks = rows.compactMap { $0["sampledPeak"] as? Int }
            let waits = engine.exportReleaseStatistics.withLock { $0 }
            evidence[label] = [
                "rows": rows, "startSpreadBytes": (starts.dropFirst().max() ?? 0) - (starts.dropFirst().min() ?? 0), "maxPeak": peaks.max() ?? 0,
                "afterJobFootprint": afterJob,
                "observedBytesPerPixel": engine.exportNeedBook.observedBytesPerPixel(model: model, precision: .fullFloat) ?? 0,
                "releaseWait": ["items": waits.items, "totalSeconds": waits.totalSeconds, "maximumSeconds": waits.maximumSeconds,
                                "timeouts": waits.timeouts, "note": "cumulative over the test's items so far"],
            ]
            // Item 1 starts cold (the decoder's own caches are empty); items 2…10 start within a flat band.
            #expect((starts.dropFirst().max() ?? 0) - (starts.dropFirst().min() ?? 0) <= ExportLimits.flatBaselineBandBytes,
                    "\(label): start footprints \(starts.map { $0 / 1_000_000 }) MB")
            #expect((peaks.max() ?? 0) <= ExportLimits.exportMemoryBudgetBytes, "\(label): peaks \(peaks.map { $0 / 1_000_000 }) MB")
            // Once the model has been seen (items 3…10; item 2's estimate is learned from item 1, which
            // started cold), the admitted estimate covers what the item really needed.
            for row in rows.dropFirst(2) {
                #expect((row["admittedNeed"] as? Int ?? 0) >= (row["needAboveStart"] as? Int ?? .max), "\(label): estimate below need: \(row)")
            }
            #expect(afterJob <= ExportLimits.editingMemoryBudgetBytes, "\(label): \(afterJob / 1_000_000) MB after the job (editing budget, ADR-106)")
        }
        writeS06Evidence("M5-consecutive-tiff16.json", evidence)
    }

    @Test("M4: provider bands of 512 rows with 0, 32 and 128 rows of overlap versus the whole frame (CR3 decoder 8)", .enabled(if: enabled))
    func m4OverlappingBands() throws {
        let context = try MetalRenderContext(computeLibraryURL: photoImagingComputeMetallib)
        let provider = CIRAWFilterProvider(renderContext: context)
        var rows: [[String: Any]] = []
        for url in S04OrientationAndRealPhotoTests.corpusFiles(["r7"]).prefix(3) {
            let handle = try S04OrientationAndRealPhotoTests.handle(url)
            let inspection = provider.inspect(handle)
            let (config, _) = S04OrientationAndRealPhotoTests.config(handle, inspection)
            let full = try provider.fullResolutionImage(handle, config: config)
            let width = Int(full.extent.width), height = Int(full.extent.height)
            let whole = try Self.readbackFloat(full, rect: CGRect(x: 0, y: 0, width: width, height: height), context: context)
            for overlap in [0, 32, 128] {
                var maxDifference: Float = 0
                var differing = 0
                var total = 0
                var y = 0
                while y < height {
                    let bandRows = min(512, height - y)
                    let top = max(0, y - overlap)
                    let bottom = min(height, y + bandRows + overlap)
                    // Core Image rect of top-down rows [top, bottom).
                    let rect = CGRect(x: 0, y: height - bottom, width: width, height: bottom - top)
                    let band = try Self.readbackFloat(full, rect: rect, context: context)
                    for row in 0..<bandRows {
                        let bandRow = y + row - top
                        for x in 0..<width {
                            for channel in 0..<3 {
                                let a = whole[((y + row) * width + x) * 4 + channel]
                                let b = band[(bandRow * width + x) * 4 + channel]
                                let difference = abs(a - b)
                                total += 1
                                if difference > 0 { differing += 1 }
                                maxDifference = max(maxDifference, difference)
                            }
                        }
                    }
                    y += bandRows
                }
                rows.append(["camera": handle.cameraModel ?? "unknown", "decoder": config.decoderVersion, "overlapRows": overlap,
                             "maxAbsDiff": Double(maxDifference), "fractionDiffering": Double(differing) / Double(max(1, total)),
                             "bitIdentical": differing == 0])
            }
        }
        writeS06Evidence("M4-overlapping-provider-bands.json", ["rows": rows, "bandRows": 512,
                                                                 "decision": "banded provider export is allowed only where every overlap row is bit-identical (C6-3)"])
        #expect(!rows.isEmpty)
    }

    /// Top-down float RGBA of `rect` (Core Image coordinates) of the provider image, rendered in
    /// one go through a short-lived provider context into a shared RGBA32Float texture.
    static func readbackFloat(_ image: CIImage, rect: CGRect, context: MetalRenderContext) throws -> [Float] {
        let width = Int(rect.width), height = Int(rect.height)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        descriptor.storageMode = .shared
        let texture = try #require(context.device.makeTexture(descriptor: descriptor))
        let cropped = image.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
        try context.renderProviderFloat(cropped, into: texture, context: context.makeEphemeralProviderContext())
        var out = [Float](repeating: 0, count: width * height * 4)
        out.withUnsafeMutableBytes { raw in
            texture.getBytes(raw.baseAddress!, bytesPerRow: width * 16, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        return out
    }
}

/// Counts bytes without keeping them (M1/M2: the encoder's own memory, not the sink's).
final class CountingSink: OutputByteSink, @unchecked Sendable {
    private(set) var bytesWritten: Int64 = 0
    var firstError: PhotoError? { nil }
    func write(_ bytes: UnsafeRawBufferPointer) -> Bool {
        bytesWritten += Int64(bytes.count)
        return true
    }
}

/// A JSON row crossing the lane boundary (values are plain numbers and strings).
struct SendableRow: @unchecked Sendable {
    let value: [String: Any]
    init(_ value: [String: Any]) { self.value = value }
}
