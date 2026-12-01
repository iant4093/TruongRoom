import Foundation
import Testing
import PhotoContracts
import PhotoDomain
import PhotoParsers
@testable import PhotoImaging

/// ADR-143 item 3: the Develop fit and 100 % renders' memory footprint, before and after the RGB handoffs moved to
/// float32 (`.RGBAf` intermediates for the five RGB kernels in the half-float Develop context).
///
/// HEAVY: runs only with `TR_ADR143_FOOTPRINT=<label>` (for example `before` on origin/main with this file added, `after`
/// on the ADR-143 branch) and the S03 corpus clone (`--s03-corpus`); otherwise NOT RUN. One label per process (ADR-092:
/// the decoder and the allocator keep state per process). Measured, not asserted against a line (budgets unchanged,
/// ADR-106: 8 GiB editing).
///
/// In the process: the corpus's first decodable R7 file, a new engine with the synthetic test look, the fit surface
/// materialized, then 3 fit renders (1600 × 1200 canvas) and, after the 100 % surface of a centred 1600 × 1200 region is
/// materialized, 3 100 % renders of that region, each with its own recipe hash so no frame is served from a cache. The
/// recipe runs all five RGB kernels (camera look, Texture + Clarity, tone curve, sharpening with Masking, a 1.72°
/// rotation). Per phase: the process footprint before, the kernel's interval maximum during the phase (reset at its
/// start), and the footprint after. JSON: `ADR143-footprint-<label>.json` in `--s14-evidence`.
@Suite("ADR-143 FOOTPRINT: Develop fit and 100 % render footprint (heavy; TR_ADR143_FOOTPRINT)", .serialized)
struct ADR143DevelopFootprintTests {
    static let label = ProcessInfo.processInfo.environment["TR_ADR143_FOOTPRINT"].flatMap { $0.isEmpty ? nil : $0 }
    static let enabled = label != nil && corpusFolder != nil && photoImagingMetallib != nil

    static func rusage() -> rusage_info_v4 {
        var info = rusage_info_v4()
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        return info
    }

    @Test("FOOTPRINT: Develop fit and 100 % renders of the five-RGB-kernel recipe on a real R7 file (one label per process)", .enabled(if: enabled))
    func measure() async throws {
        let label = try #require(Self.label)
        let url = try #require(S04OrientationAndRealPhotoTests.corpusFiles(["r7"]).first { url in
            (try? S04OrientationAndRealPhotoTests.handle(url)).map { S04OrientationAndRealPhotoTests.provider.inspect($0).decodability.isDecodable } ?? false
        }, "the corpus has a decodable R7 file")
        let handle = try S04OrientationAndRealPhotoTests.handle(url)
        let store = S18CameraLookImagingTests.store()
        let look = try S18CameraLookImagingTests.reference(store, id: "test.synthetic.a", version: 1)
        var configuration = DevelopRenderEngine.Configuration(kernelLibraryURL: photoImagingMetallib)
        configuration.cameraLookStore = store
        let engine = try DevelopRenderEngine(configuration: configuration, digester: TestDigester(), diskCache: nil)
        defer { engine.shutdown() }
        let inspection = try await engine.inspect(handle, decoderSelection: RecipeProviderConfig.providerDefault, priority: .activeFit)
        _ = try await engine.materializeFit(handle, inspection: inspection, priority: .activeFit)
        let values = DevelopValues(
            exposure: try ExposureValue(hundredths: 30), basicTone: try BasicToneValues(contrast: 30, highlights: -40, shadows: 25),
            sharpen: try SharpenValues(amount: 80, radiusTenths: 10, detail: 40, masking: 30),
            detailBand: try DetailBandValues(texture: 50, clarity: 40), presence: try PresenceValues(saturation: 10, vibrance: 20),
            toneCurve: try S11CurveOperatorTests.values(master: S11CurveOperatorTests.k5),
            crop: try CropValues(angleHundredths: 172, constrain: false), cameraLook: CameraLookValues(look: look)
        )
        let canvas = (1600, 1200)
        let variant = VariantID()
        var generation: Int64 = 0
        func request(_ quality: RenderQuality, zoom: ZoomLevel, region: PixelRect?) -> RenderRequest {
            generation += 1
            return RenderRequest(variantID: variant, generation: generation, source: handle, values: values,
                                 recipeHash: TestDigester().sha256(of: Data("adr143-\(label)-\(generation)".utf8)), quality: quality,
                                 view: ViewTransform(zoom: zoom, center: .center, canvasPixelWidth: canvas.0, canvasPixelHeight: canvas.1),
                                 region: region, diagnostic: .none, display: .sRGBFallback, inputTimestamp: nil)
        }
        func phase(_ name: String, _ body: () async throws -> Void) async throws -> [String: Any] {
            let before = Self.rusage().ri_phys_footprint
            _ = Self.rusage() // the interval maximum below is reset by reading it once more
            var reset = rusage_info_v4()
            _ = withUnsafeMutablePointer(to: &reset) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
            }
            let started = MetalRenderContext.now()
            try await body()
            let seconds = MetalRenderContext.now() - started
            let info = Self.rusage()
            return ["phase": name, "footprintBefore": before, "intervalMaxDuring": info.ri_interval_max_phys_footprint,
                    "peakAboveBefore": Int64(info.ri_interval_max_phys_footprint) - Int64(before), "footprintAfter": info.ri_phys_footprint,
                    "seconds": seconds]
        }
        var rows: [[String: Any]] = []
        rows.append(try await phase("fit x3") {
            for _ in 0..<3 { _ = try await engine.render(request(.fit, zoom: .fit, region: nil)) }
        })
        let oriented = handle.orientation.orientedSize(width: handle.declaredWidth, height: handle.declaredHeight)
        let plan = GeometryPlan(values: values, sourceWidth: oriented.width, sourceHeight: oriented.height)
        let region = PixelRect(x: max(0, (plan.outputWidth - canvas.0) / 2), y: max(0, (plan.outputHeight - canvas.1) / 2),
                               width: min(canvas.0, plan.outputWidth), height: min(canvas.1, plan.outputHeight))
        rows.append(try await phase("materialize 100 %") {
            _ = try await engine.materializeFull(handle, inspection: inspection, visible: region)
        })
        rows.append(try await phase("100 % x3") {
            for _ in 0..<3 { _ = try await engine.render(request(.full, zoom: .actualPixels, region: region)) }
        })
        let statistics = engine.statistics()
        let opaque = String(ParserSHA256.digest([UInt8](url.lastPathComponent.utf8)).map { String(format: "%02x", $0) }.joined().prefix(12))
        writeS14Evidence("ADR143-footprint-\(label).json", [
            "label": label, "file": opaque, "megapixels": Double(oriented.width * oriented.height) / 1e6,
            "rgbHandoffFormat": "\(PhotoImagingKernels.kernelVersion >= 8 ? "RGBAf (ADR-143)" : "working format (before ADR-143)")",
            "kernelVersion": PhotoImagingKernels.kernelVersion, "phases": rows,
            "sharpenThresholdsComputed": statistics.sharpenThresholdsComputed,
            "tool": "proc_pid_rusage RUSAGE_INFO_V4: ri_phys_footprint before/after, ri_interval_max_phys_footprint (reset at each phase start)",
            "timing": "report-only, measured under shared load",
        ])
        #expect(rows.count == 3)
    }
}
