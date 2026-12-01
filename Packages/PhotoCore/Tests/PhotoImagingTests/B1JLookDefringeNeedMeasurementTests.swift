import Foundation
import Testing
import PhotoContracts
import PhotoDomain
import PhotoParsers
@testable import PhotoImaging

/// Batch B1-J lease pass: M-LOOK-NEED and M-DF-NEED (`ExportNeedBook.Item`, ExportRenderer.swift).
/// A looked (S18a camera look) or defringed (S17d) export item is admitted on the need observed for
/// plain items of its camera model and precision (it is NOT its own population). This measures it.
///
/// PREDECLARED LINE (written before any run; nothing in product code changes on a FAIL):
///   For each (body, precision) measured and each variant V in {look, defringe}:
///     PASS  iff  peak(V item) ≤ 1.15 × peak(plain item)
///     FAIL  otherwise (a FAIL makes V a population of its own; it is reported, never a budget change).
///   peak = the engine's measured need for the item: its own 20 ms `ExportPeakObserver`, peak above
///   the item's starting footprint, as `ExportNeedBook` records it and S07 G2 reports it
///   (`observedNeed(model:precision:pixels:)` on a new engine). Every run of a variant is compared,
///   and the variant's WORST (largest) run against the plain variant's SMALLEST run decides, so no
///   favourable pairing can hide an excess. 1.15 is `ExportNeedBook.marginPercent` (115 %).
///   Also reported (not deciding): the worst variant run against the LARGEST plain run, which is the
///   population's observed need as the book would hold it after those plain items.
///
/// HEAVY: runs only with `TR_B1J_NEED=plain|look|defringe`, `TR_B1J_NEED_BODY=<camera model>` and
/// the S03 corpus clone (`--s03-corpus`), otherwise NOT RUN. One variant per PROCESS (ADR-092:
/// Apple's decoder and the allocator keep state per process), so every variant starts from the same
/// process state; `TR_B1J_NEED_RUN` labels the repeat. In the process, as S07 G2: the body's
/// highest-ISO file inside the export limit, 16-bit TIFF (full float) then JPEG (half float), each
/// on a new engine, rendered through the real export path (`lease.render(ExportRenderRequest…)`)
/// and encoded inside the lease.
///
/// Recipes: plain = EV 0 (S07's baseline); look = plain + the committed synthetic test look
/// `test.synthetic.a` v1 (Tests/Fixtures/camera-looks/valid; a 17³ residual table, per-channel tone),
/// served by a `CameraLookStore` test location and accepted by `CameraLookGuard` on the export path
/// (the fixtures are for the Canon EOS R7 on apple.cirawfilter, so the look variant runs only on that
/// body); defringe = plain + Purple Amount 20 and Green Amount 20, default hue windows (30–70, 40–60).
/// JSON goes to `--s06-evidence` as `B1J-need-<variant>-<body>-run<N>.json`; file identities are opaque.
@Suite("B1-J M-LOOK-NEED / M-DF-NEED: looked and defringed export items against plain items (heavy; TR_B1J_NEED)", .serialized)
struct B1JLookDefringeNeedMeasurementTests {
    static let environment = ProcessInfo.processInfo.environment
    static let variant = environment["TR_B1J_NEED"].flatMap { ["plain", "look", "defringe"].contains($0) ? $0 : nil }
    static let body = environment["TR_B1J_NEED_BODY"].flatMap { $0.isEmpty ? nil : $0 }
    static let run = environment["TR_B1J_NEED_RUN"].flatMap { $0.isEmpty ? nil : $0 } ?? "1"
    /// ADR-096: the defringe variant measures nothing while Defringe is inert (its item renders as the plain one), so
    /// it is NOT RUN by design ("Defringe deferred to R1") until the switch is on; plain and look run as before.
    /// ADR-102 removed the 36 MP export ceiling; this measurement still selects files up to 36 MP,
    /// the whole-frame population M-LOOK-NEED / M-DF-NEED compare against.
    static let measuredPixels = 36_000_000
    static let enabled = variant != nil && body != nil && corpusFolder != nil && photoImagingMetallib != nil
        && (variant != "defringe" || DefringeAvailability.isEnabled)

    @Test("M-LOOK-NEED / M-DF-NEED: one variant's measured export need per precision (one process per variant)", .enabled(if: enabled))
    func measure() async throws {
        let variant = try #require(Self.variant)
        let model = try #require(Self.body)
        let candidates = S04OrientationAndRealPhotoTests.corpusFiles(["highiso", "portrait", "r7", "user"]).compactMap { url -> (URL, Int)? in
            guard case .photo(let metadata) = ImageIOMetadataReader().readMetadata(at: url), metadata.model == model,
                  metadata.width * metadata.height <= Self.measuredPixels
            else { return nil }
            return (url, metadata.iso ?? 0)
        }.sorted { ($0.1, $0.0.lastPathComponent) > ($1.1, $1.0.lastPathComponent) }
        let (url, iso) = try #require(candidates.first, "no \(model) file up to 36 MP in the corpus")
        let opaque = ParserSHA256.digest([UInt8](url.lastPathComponent.utf8)).map { String(format: "%02x", $0) }.joined().prefix(12)
        let handle = try S04OrientationAndRealPhotoTests.handle(url)
        let lookStore = S18CameraLookImagingTests.store()
        let lookReference = try S18CameraLookImagingTests.reference(lookStore, id: "test.synthetic.a", version: 1)

        let plain = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: try ExposureValue(hundredths: 0))
        let recipe: DevelopRecipe = switch variant {
        case "look": plain.with(cameraLook: CameraLookValues(look: lookReference))
        case "defringe": plain.with(defringe: try DefringeValues(purpleAmount: 20, greenAmount: 20))
        default: plain
        }

        var rows: [[String: Any]] = []
        for format in [ExportFormat.tiff, .jpeg] {
            // A new engine: nothing observed yet for this model (as S07 G2). Every variant's engine
            // carries the same look store, so the plain and defringe engines differ from the look
            // engine only by the recipe.
            var configuration = DevelopRenderEngine.Configuration(kernelLibraryURL: photoImagingMetallib)
            configuration.cameraLookStore = lookStore
            let engine = try DevelopRenderEngine(configuration: configuration, digester: TestDigester(), diskCache: nil)
            defer { engine.shutdown() }
            let inspection = try await engine.inspectForExport(handle)
            if variant == "look" {
                // The guard the export path runs accepts the look for this source (else the render throws).
                try CameraLookGuard.check(recipe.values, inspection: inspection.inspection, cameraModel: handle.cameraModel, looks: engine.cameraLooks)
            }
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
            let need = engine.exportNeed(descriptor)
            #expect(!need.observed, "a new engine has not seen this model")
            let admission = engine.admitExport(descriptor)
            let start = MetalRenderContext.physicalFootprint()
            let clock = ContinuousClock()
            let began = clock.now
            let renderRecipe = recipe
            let (lifetime, providerMs, graphMs, bands, afterProvider) = try await engine.withExportLease(for: descriptor) { lease -> (Int, Int, Int, Int, Int) in
                let outcome = try lease.render(ExportRenderRequest(source: handle, inspection: inspection, recipe: renderRecipe, bitDepth: format.defaultBitDepth)) { _ in }
                let sink = CountingSink()
                _ = try encoder.encode(outcome.raster, metadata: .requiredOnly(software: "B1J-need"), settings: settings, sink: .consumer(sink),
                                       isCancelled: { false })
                return (lease.lifetimeMaximumFootprint, outcome.providerMilliseconds, outcome.graphMilliseconds, outcome.bands,
                        outcome.footprintAfterProvider)
            }
            let elapsed = clock.now - began
            engine.endExportAdmission()
            let measured = engine.exportNeedBook.observedNeed(model: handle.cameraModel, precision: descriptor.renderPrecision, pixels: pixels) ?? -1
            let lookBuilds = engine.cameraLooks.counts.builds
            if variant == "look" {
                #expect(lookBuilds >= 1, "the look's tables were built: the look was rendered")
            } else {
                #expect(lookBuilds == 0, "no look rendered in a \(variant) item")
            }
            rows.append([
                "variant": variant, "run": Self.run, "model": model, "file": String(opaque), "iso": iso, "pixels": pixels,
                "megapixels": Double(pixels) / 1e6, "format": format.rawValue, "precision": descriptor.renderPrecision.rawValue,
                "admittedNeedBytes": need.bytes, "admission": "\(admission)", "startFootprintBytes": start,
                "measuredNeedBytes": measured, "measuredBytesPerPixel": Double(measured) / Double(max(1, pixels)),
                "kernelLifetimeMaxBytes": lifetime, "footprintAfterProviderBytes": afterProvider,
                "wallSeconds": Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18,
                "providerMilliseconds": providerMs, "graphMilliseconds": graphMs, "bands": bands, "lookTableBuilds": lookBuilds,
                "exportBudgetBytes": ExportLimits.exportMemoryBudgetBytes,
            ])
            #expect(measured > 0, "\(model) \(format.rawValue) \(variant): the engine measured the item")
            #expect(start + measured <= ExportLimits.exportMemoryBudgetBytes, "\(model) \(format.rawValue) \(variant): peak \(start + measured)")
        }
        let name = "B1J-need-\(variant)-" + model.replacingOccurrences(of: " ", with: "-") + "-run\(Self.run).json"
        writeS06Evidence(name, [
            "rows": rows, "process": "one variant per process (ADR-092); TIFF then JPEG, a new engine each",
            "recipe": variant == "look" ? "EV 0 + test.synthetic.a v1 (synthetic test look, 17^3 residual)"
                : variant == "defringe" ? "EV 0 + defringe purple 20 (30-70), green 20 (40-60)" : "EV 0 (S07 baseline)",
            "sampler": "the engine's own ExportPeakObserver (20 ms, peak above the item's starting footprint) and the kernel lifetime maximum",
            "timing": "measured under shared load",
            "predeclaredLine": "PASS iff peak(variant item) <= 1.15 x peak(plain item) per (body, precision); worst variant run vs smallest plain run",
            "note": "file identities are opaque (truncated SHA-256 of the file name); no names or paths",
        ])
    }
}
