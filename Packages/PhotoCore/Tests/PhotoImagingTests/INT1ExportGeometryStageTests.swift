import CoreGraphics
import CoreImage
import Foundation
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// Tests/Fixtures/export-geometry-stage (make_int1_fixtures.py): a synthetic linear Rec. 2020
/// surface and, per case, the 16-bit sRGB codes the composed independent reference
/// (export_geometry_stage_reference.py = s16_oracle + output_stage_reference + watermark_reference)
/// gives for one export of it.
struct INT1StageFixtures: Decodable {
    struct Resize: Decodable {
        let mode: String
        let a: Int?
        let b: Int?
        let dontEnlarge: Bool
        let ppi: Int

        var settings: ExportResizeSettings {
            ExportResizeSettings(mode: ExportResizeMode(rawValue: mode) ?? .none, a: a.map { Decimal($0) }, b: b.map { Decimal($0) }, unit: .px,
                                 dontEnlarge: dontEnlarge, ppi: ppi)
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

    struct Spec: Decodable {
        struct Image: Decodable {
            let sha256: String
            let width: Int
            let height: Int
        }

        let image: Image
        let sizePermille: Int
        let opacity: Int
        let anchor: String
        let insetXPermille: Int
        let insetYPermille: Int
        let rotation: Int
    }

    struct Watermark: Decodable {
        let file: String
        let spec: Spec
        let rect: [Int]
    }

    struct Case: Decodable {
        let name: String
        let file: String
        let crop: S16ImagingFixtures.Crop
        let perspective: S16bImagingFixtures.Perspective?
        let settings: Settings
        let watermark: Watermark?
        let frame: [Int]
        let output: [Int]
        let operators: [String]
        let tileInvariance: String
    }

    struct Tolerance: Decodable {
        let maxAbs: Int
        let meanAbs: Double
        let bias: Double
    }

    struct Source: Decodable {
        let file: String
        let width: Int
        let height: Int
    }

    let source: Source
    let tolerance: Tolerance
    let cases: [Case]

    static let folder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Tests/Fixtures/export-geometry-stage", directoryHint: .isDirectory)

    static func load() throws -> INT1StageFixtures {
        try JSONDecoder().decode(INT1StageFixtures.self, from: Data(contentsOf: folder.appending(path: "manifest.json")))
    }

    static func u32(_ data: Data, _ offset: Int) -> Int {
        Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }.littleEndian)
    }

    /// The stand-in for the provider surface (linear Rec. 2020 RGBA).
    func surface() throws -> FloatImage {
        let data = try Data(contentsOf: Self.folder.appending(path: source.file))
        try #require(data.prefix(4) == Data("TRGI".utf8) && Self.u32(data, 4) == 1, "a version 1 source file")
        let width = Self.u32(data, 8), height = Self.u32(data, 12), channels = Self.u32(data, 16)
        try #require(width == source.width && height == source.height && channels == 4 && data.count == 20 + width * height * 16)
        let samples = (0..<(width * height * 4)).map { index in
            Float(bitPattern: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 20 + index * 4, as: UInt32.self) }.littleEndian)
        }
        return FloatImage(width: width, height: height, channels: 4, samples: samples)
    }

    /// The expected codes of one case: (width, height, codes RGB row-major).
    static func expected(_ item: Case) throws -> (width: Int, height: Int, codes: [UInt16]) {
        let data = try Data(contentsOf: folder.appending(path: item.file))
        try #require(data.prefix(4) == Data("TRGE".utf8) && u32(data, 4) == 1, "\(item.name): a version 1 expectation")
        let width = u32(data, 8), height = u32(data, 12)
        try #require(data.count == 16 + width * height * 6, "\(item.name): size")
        let codes = (0..<(width * height * 3)).map { index in
            UInt16(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 16 + index * 2, as: UInt16.self) })
        }
        return (width, height, codes)
    }

    static func values(_ item: Case) throws -> DevelopValues {
        DevelopValues(crop: try item.crop.values, perspective: try item.perspective?.values ?? .identity)
    }

    static func watermark(_ item: Case) throws -> WatermarkRenderInput? {
        guard let mark = item.watermark else { return nil }
        let bytes = try Data(contentsOf: folder.deletingLastPathComponent().appending(path: "watermark/images/\(mark.file)"))
        let spec = WatermarkSpec(
            kind: .image, image: WatermarkImageReference(sha256: mark.spec.image.sha256, width: mark.spec.image.width, height: mark.spec.image.height,
                                                         format: .png),
            sizePermille: mark.spec.sizePermille, opacity: mark.spec.opacity, anchor: WatermarkAnchor(rawValue: mark.spec.anchor) ?? .bottomRight,
            insetXPermille: mark.spec.insetXPermille, insetYPermille: mark.spec.insetYPermille, rotation: mark.spec.rotation
        )
        return WatermarkRenderInput(spec: spec, specHash: String(repeating: "e", count: 64), text: nil, imageBytes: bytes)
    }
}

/// INT-1 imaging tests (synthetic; GPU, phase 2 under the heavy lease): the export output stage
/// (resize → output sharpening → watermark → quantize) takes the **full graph output after
/// geometry**, rendered in S16's output tiles, so a cropped, straightened, turned, flipped or
/// perspective-corrected photo is resized, sharpened and watermarked (never refused).
///
/// - T-INT1-1: every case against the composed independent reference (predeclared: the lossless16
///   tolerance of V162, max |Δ| ≤ 64, mean ≤ 8, |bias| ≤ 4 LSB16 per channel);
/// - T-INT1-2: tiles and bands change nothing: standard 512 tiles/bands, one whole tile and band,
///   and odd 13-px tiles in 7-row bands give the same raster: bit for bit when the geometry lands on
///   texel centres (a pure turn and flip on whole pixels), else within S16's anchor tolerance
///   (≤ 2 LSB16; the map is evaluated in float32 relative to each tile's centre);
/// - T-INT1-3: the stage reports the frame as its source and the oracle's operators; the
///   watermark's box is the oracle's box on the final output frame.
@Suite("INT-1 imaging: the output stage on the graph output after geometry (T-INT1-1…3)", .serialized)
struct INT1ExportGeometryStageTests {
    static let enabled = photoImagingMetallib != nil

    static func engine() throws -> DevelopRenderEngine {
        try DevelopRenderEngine(configuration: DevelopRenderEngine.Configuration(kernelLibraryURL: photoImagingMetallib),
                                digester: TestDigester(), diskCache: nil)
    }

    static func codes(_ raster: OutputRaster) -> [UInt16] {
        var out = [UInt16](repeating: 0, count: raster.width * raster.height * 3)
        for y in 0..<raster.height {
            for x in 0..<(raster.width * 3) {
                out[y * raster.width * 3 + x] = raster.bytes.load(fromByteOffset: y * raster.rowBytes + x * 2, as: UInt16.self)
            }
        }
        return out
    }

    static func render(_ engine: DevelopRenderEngine, _ fixtures: INT1StageFixtures, _ item: INT1StageFixtures.Case, surface: FloatImage,
                       banding: OutputStageBanding = .standard) throws -> (codes: [UInt16], width: Int, height: Int, plan: OutputStagePlan) {
        let result = try engine.renderOutputStageForTesting(
            surface, values: try INT1StageFixtures.values(item), resize: item.settings.resize.settings,
            sharpening: item.settings.sharpening.settings, watermark: try INT1StageFixtures.watermark(item), bitDepth: 16, colorEncoding: .srgb,
            banding: banding
        )
        return (codes(result.raster), result.raster.width, result.raster.height, result.plan)
    }

    @Test("T-INT1-1/3: every case (crop + straighten, turn + flip, fill, perspective, Don't enlarge on a small crop; with resize, sharpening and image marks) equals the composed independent reference within the lossless16 tolerance; the stage starts from the frame",
          .enabled(if: enabled))
    func matchesComposedReference() throws {
        let fixtures = try INT1StageFixtures.load()
        let surface = try fixtures.surface()
        let engine = try Self.engine()
        defer { engine.shutdown() }
        var rows: [[String: Any]] = []
        for item in fixtures.cases {
            let expected = try INT1StageFixtures.expected(item)
            let rendered = try Self.render(engine, fixtures, item, surface: surface)
            #expect([rendered.width, rendered.height] == item.output && [expected.width, expected.height] == item.output, "\(item.name): size")
            #expect([rendered.plan.sourceSize.width, rendered.plan.sourceSize.height] == item.frame, "\(item.name): the stage's source is the frame")
            #expect(rendered.plan.operators == item.operators, "\(item.name): operators")
            guard rendered.codes.count == expected.codes.count else { continue }
            var worst = 0, total = 0.0
            var bias = [0.0, 0.0, 0.0]
            for index in rendered.codes.indices {
                let delta = Int(rendered.codes[index]) - Int(expected.codes[index])
                worst = max(worst, abs(delta))
                total += Double(abs(delta))
                bias[index % 3] += Double(delta)
            }
            let pixels = Double(rendered.width * rendered.height)
            let mean = total / Double(rendered.codes.count)
            bias = bias.map { $0 / pixels }
            #expect(worst <= fixtures.tolerance.maxAbs && mean <= fixtures.tolerance.meanAbs && bias.allSatisfy { abs($0) <= fixtures.tolerance.bias },
                    "\(item.name): max \(worst), mean \(mean), bias \(bias) LSB16")
            rows.append(["case": item.name, "maxAbs": worst, "meanAbs": mean, "bias": bias, "output": item.output, "frame": item.frame])
        }
        writeS21bEvidence("INT1-T1-composed-reference.json", ["rows": rows, "tolerance": ["maxAbs": 64, "meanAbs": 8, "bias": 4]])
        #expect(rows.count == fixtures.cases.count)
    }

    @Test("T-INT1-2: tiles and bands change nothing: 512-px tiles in 512-row bands, one whole tile and band, and 13-px tiles in 7-row bands give the same raster (bit for bit for texel-aligned geometry, else ≤ 2 LSB16)",
          .enabled(if: enabled))
    func tilesAndBandsEqualWhole() throws {
        let fixtures = try INT1StageFixtures.load()
        let surface = try fixtures.surface()
        let engine = try Self.engine()
        defer { engine.shutdown() }
        var rows: [[String: Any]] = []
        for item in fixtures.cases {
            let standard = try Self.render(engine, fixtures, item, surface: surface)
            let whole = try Self.render(engine, fixtures, item, surface: surface, banding: OutputStageBanding(bandRows: 4096, tileSize: 4096))
            let odd = try Self.render(engine, fixtures, item, surface: surface, banding: OutputStageBanding(bandRows: 7, tileSize: 13))
            func worst(_ a: [UInt16], _ b: [UInt16]) -> Int {
                guard a.count == b.count else { return .max }
                return zip(a, b).reduce(0) { max($0, abs(Int($1.0) - Int($1.1))) }
            }
            let wholeDelta = worst(standard.codes, whole.codes), oddDelta = worst(standard.codes, odd.codes)
            if item.tileInvariance == "exact" {
                #expect(wholeDelta == 0 && oddDelta == 0, "\(item.name): texel-aligned geometry is bit-exact in any tiling (\(wholeDelta), \(oddDelta))")
            } else {
                #expect(wholeDelta <= 2 && oddDelta <= 2, "\(item.name): within S16's anchor tolerance (\(wholeDelta), \(oddDelta) LSB16)")
            }
            rows.append(["case": item.name, "wholeMaxAbs": wholeDelta, "oddMaxAbs": oddDelta, "invariance": item.tileInvariance])
        }
        writeS21bEvidence("INT1-T2-tiles-bands.json", ["rows": rows])
    }

    @Test("T-INT1-2 (stage half): without a geometry node the stage reads whole-frame bands; 7-row bands equal 512-row bands bit for bit (S21b's banding rule is kept)",
          .enabled(if: enabled))
    func wholeFrameBandsAreExact() throws {
        let fixtures = try INT1StageFixtures.load()
        let surface = try fixtures.surface()
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let resize = ExportResizeSettings(mode: .longEdge, a: 70, b: nil, unit: .px, dontEnlarge: true, ppi: 240)
        let sharpening = ExportSharpeningSettings(medium: .screen, amount: .high)
        let standard = try engine.renderOutputStageForTesting(surface, values: .identity, resize: resize, sharpening: sharpening)
        let odd = try engine.renderOutputStageForTesting(surface, values: .identity, resize: resize, sharpening: sharpening,
                                                         banding: OutputStageBanding(bandRows: 7, tileSize: 13))
        #expect(standard.plan.sourceSize == OutputPixelSize(width: 128, height: 96) && standard.raster.width == 70)
        #expect(Self.codes(standard.raster) == Self.codes(odd.raster))
        #expect(odd.bands > standard.bands, "the odd banding ran more bands")
    }

    // MARK: Real photos (explicit corpus only; HEAVY in phase 2, one at a time under the heavy lease)

    static let corpusEnabled = corpusFolder != nil && photoImagingMetallib != nil
    static let measure = ProcessInfo.processInfo.environment["TR_INT1_MEASURE"] == "1" && corpusEnabled

    /// 0.9 × 0.9 of the frame, straightened 3.5°, optionally a quarter turn (free aspect).
    static func r7Crop(quarterTurns: Int) throws -> CropValues {
        try CropValues(left: 50_000, top: 50_000, right: 950_000, bottom: 950_000, angleHundredths: 350, aspect: .free,
                       dihedral: DihedralTransform(quarterTurns: quarterTurns, flipH: false), constrain: false)
    }

    static func textMark() -> WatermarkRenderInput {
        WatermarkRenderInput(spec: .defaultTextSpec, specHash: String(repeating: "f", count: 64), text: "© 2026 INT-1", imageBytes: nil)
    }

    static func request(_ engine: DevelopRenderEngine, _ url: URL, crop: CropValues, settings: ExportSettings,
                        watermark: WatermarkRenderInput? = nil) async throws -> ExportRenderRequest {
        let handle = try S04OrientationAndRealPhotoTests.handle(url)
        let inspection = try await engine.inspectForExport(handle)
        let recipe = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: .zero).with(crop: crop)
        return ExportRenderRequest(source: handle, inspection: inspection, recipe: recipe, bitDepth: settings.rasterBitDepth,
                                   colorEncoding: settings.colorEncoding, resize: settings.resize, sharpening: settings.sharpening, watermark: watermark)
    }

    static func render(_ engine: DevelopRenderEngine, _ request: ExportRenderRequest) async throws -> (S21bRealPhotoTests.Rendered, [Int]?) {
        try await engine.withExportLease { lease -> (S21bRealPhotoTests.Rendered, [Int]?) in
            let outcome = try lease.render(request) { _ in }
            let raster = outcome.raster
            return (S21bRealPhotoTests.Rendered(
                bytes: Data(bytes: raster.bytes.baseAddress!, count: raster.byteCount), width: raster.width, height: raster.height,
                stage: outcome.outputStage, stageMilliseconds: outcome.outputStageMilliseconds, bands: outcome.bands,
                providerMilliseconds: outcome.providerMilliseconds, graphMilliseconds: outcome.graphMilliseconds
            ), outcome.watermark?.layerRect)
        }
    }

    @Test("Real R7 frames: crop + straighten + a quarter turn at long edge 2048 with Screen sharpening and a text mark exports (never refused) at 1365 × 2048 from the cropped frame; upright and seamless against CoreGraphics' downscale of the full-size cropped export; the mark changes only its layer",
          .enabled(if: corpusEnabled))
    func realCroppedResizedSharpenedMarked() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        var rows: [[String: Any]] = []
        for url in S21bRealPhotoTests.files() {
            let crop = try Self.r7Crop(quarterTurns: 1)
            let settings = ExportSettings.jpegDefault.with(resize: ExportResizeSettings(mode: .longEdge, a: 2048, unit: .px))
                .with(sharpening: ExportSharpeningSettings(medium: .screen, amount: .standard))
            let (full, _) = try await Self.render(engine, try await Self.request(engine, url, crop: crop, settings: .jpegDefault))
            #expect(full.stage == nil, "the cropped photo at original size takes S16's path")
            let (staged, _) = try await Self.render(engine, try await Self.request(engine, url, crop: crop, settings: settings))
            let (marked, layer) = try await Self.render(engine, try await Self.request(engine, url, crop: crop, settings: settings,
                                                                                         watermark: Self.textMark()))
            let frame = OutputPixelSize(width: full.width, height: full.height)
            let expected = try settings.resize.outputSize(sourceWidth: frame.width, sourceHeight: frame.height).get()
            #expect(staged.width == expected.width && staged.height == expected.height && max(staged.width, staged.height) == 2048)
            #expect(staged.stage?.sourceSize == frame, "the stage starts from the cropped, turned frame")
            #expect(staged.stage?.operators == ["OP-RESIZE-1/V1", "OP-OUTPUT-SHARPEN-1"])
            #expect(marked.stage?.operators == ["OP-RESIZE-1/V1", "OP-OUTPUT-SHARPEN-1", "OP-WATERMARK-1"])
            // Geometry sanity (not the operator's reference: the real-use run's composed oracle is).
            let unsharpened = try await Self.render(engine, try await Self.request(
                engine, url, crop: crop, settings: ExportSettings.jpegDefault.with(resize: settings.resize))).0
            let reference = try S21bRealPhotoTests.coreGraphicsDownscale(full, width: unsharpened.width, height: unsharpened.height, flipped: false)
            let flipped = try S21bRealPhotoTests.coreGraphicsDownscale(full, width: unsharpened.width, height: unsharpened.height, flipped: true)
            let upright = S21bRealPhotoTests.psnr(unsharpened.bytes, reference), upsideDown = S21bRealPhotoTests.psnr(unsharpened.bytes, flipped)
            #expect(upright >= 28 && upright > upsideDown + 3, "PSNR \(upright) dB upright, \(upsideDown) dB flipped")
            // The mark changes only its layer: outside it, the marked raster equals the unmarked one.
            let rect = try #require(layer, "the mark was drawn")
            var outside = 0
            let rowBytes = staged.width * 3
            for y in 0..<staged.height {
                let inRows = y >= rect[1] && y < rect[1] + rect[3]
                for x in 0..<staged.width where !(inRows && x >= rect[0] && x < rect[0] + rect[2]) {
                    for c in 0..<3 where staged.bytes[y * rowBytes + x * 3 + c] != marked.bytes[y * rowBytes + x * 3 + c] { outside += 1 }
                }
            }
            #expect(outside == 0, "\(outside) samples outside the mark's layer differ")
            #expect(staged.bytes != marked.bytes, "the mark was composited")
            rows.append(["file": url.lastPathComponent, "frame": "\(frame.width)x\(frame.height)", "output": "\(staged.width)x\(staged.height)",
                         "psnrUpright": upright, "psnrFlipped": upsideDown, "layer": rect, "stageMs": staged.stageMilliseconds])
        }
        writeS21bEvidence("INT1-real-photos.json", ["rows": rows])
        #expect(!rows.isEmpty)
    }

    @Test("M-INT1 (TR_INT1_MEASURE=1): time and peak footprint of the combined path (crop + straighten at long edge 2048 and at full size, Screen sharpening, a text mark) against the descriptor's estimate; under the 3 GiB FAIL line",
          .enabled(if: measure))
    func measureCombinedPath() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        var rows: [[String: Any]] = []
        let sharpening = ExportSharpeningSettings(medium: .screen, amount: .standard)
        let variants: [(String, ExportSettings, Bool)] = [
            ("crop, long 2048 + sharpen + mark", ExportSettings.jpegDefault.with(resize: ExportResizeSettings(mode: .longEdge, a: 2048, unit: .px))
                .with(sharpening: sharpening), true),
            ("crop, full size + sharpen", ExportSettings(format: .tiff).with(sharpening: sharpening), false),
        ]
        for url in S21bRealPhotoTests.files() {
            let handle = try S04OrientationAndRealPhotoTests.handle(url)
            let oriented = handle.orientation.orientedSize(width: handle.declaredWidth, height: handle.declaredHeight)
            let crop = try Self.r7Crop(quarterTurns: 0)
            let frame = ExportFrame.size(DevelopValues(crop: crop), orientedWidth: oriented.width, orientedHeight: oriented.height)
            for (label, settings, mark) in variants {
                let request = try await Self.request(engine, url, crop: crop, settings: settings, watermark: mark ? Self.textMark() : nil)
                let baseline = MetalRenderContext.physicalFootprint()
                let row = try await engine.withExportLease { lease -> SendableRow in
                    let (outcome, peak) = try S06MeasurementTests.sampled { try lease.render(request) { _ in } }
                    return SendableRow([
                        "output": "\(outcome.raster.width)x\(outcome.raster.height)", "providerMs": outcome.providerMilliseconds,
                        "graphMs": outcome.graphMilliseconds, "stageMs": outcome.outputStageMilliseconds, "bands": outcome.bands,
                        "sampledPeakFootprint": peak, "lifetimeMax": lease.lifetimeMaximumFootprint,
                    ])
                }.value
                var measured = row
                let descriptor = ExportItemDescriptor(jobID: JobID(), itemID: 0, attempt: 1, width: oriented.width, height: oriented.height,
                                                      settings: mark ? settings.with(watermark: ExportWatermarkReference(
                                                          id: "m", specHash: String(repeating: "f", count: 64), spec: .defaultTextSpec)) : settings,
                                                      encoderIdentity: "measure", encoderResidentBytes: 0, outputEstimateBytes: 0, geometryFrame: frame)
                let peak = measured["sampledPeakFootprint"] as? Int ?? 0
                measured["variant"] = label
                measured["source"] = "\(oriented.width)x\(oriented.height)"
                measured["frame"] = "\(frame.width)x\(frame.height)"
                measured["baselineFootprint"] = baseline
                measured["peakDelta"] = peak - baseline
                measured["estimateResident"] = descriptor.estimate.residentBytes
                #expect(peak <= 3 << 30, "\(label): the process footprint stays under 3 GiB")
                rows.append(measured)
            }
        }
        writeS21bEvidence("M-INT1-combined-path.json", [
            "rows": rows, "sampler": "in-process 4 Hz phys_footprint + kernel lifetime max (the external 0.25 s sampler of the real-use run is the peak oracle)",
            "budgetBytes": 3 << 30,
        ])
        #expect(!rows.isEmpty)
    }
}
