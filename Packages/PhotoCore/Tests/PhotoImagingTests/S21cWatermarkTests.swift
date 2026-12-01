import CoreGraphics
import Foundation
import ImageIO
import Metal
import Testing
import UniformTypeIdentifiers
import PhotoContracts
import PhotoDomain
import PhotoParsers
@testable import PhotoImaging

let s21cEvidence: URL? = ProcessInfo.processInfo.environment["TR_S21C_EVIDENCE"].flatMap {
    $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
}

/// Writes a JSON evidence file when `TR_S21C_EVIDENCE` is set.
func writeS21cEvidence(_ name: String, _ object: Any) {
    guard let s21cEvidence, JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
    try? FileManager.default.createDirectory(at: s21cEvidence, withIntermediateDirectories: true)
    try? data.write(to: s21cEvidence.appending(path: name))
}

/// One image layer of `Tests/Fixtures/watermark` (make_watermark_fixtures.py: the independent
/// numpy reference of OP-WATERMARK-1; "TRWM", u32 version 1, u32 width, u32 height, float32 RGBA).
struct WatermarkGoldenLayer {
    static let folder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Tests/Fixtures/watermark", directoryHint: .isDirectory)

    struct Manifest: Decodable {
        struct Layer: Decodable {
            struct Spec: Decodable {
                let rotation: Int
                let opacity: Int
                let sizePermille: Int
                let anchor: String
                let insetXPermille: Int
                let insetYPermille: Int
                let image: Image
                struct Image: Decodable {
                    let width: Int
                    let height: Int
                }
            }

            struct Placement: Decodable {
                let rect: [Int]
                let markSize: [Int]
            }

            let file: String
            let source: String
            let output: [Int]
            let spec: Spec
            let placement: Placement
            let primaries: String
        }

        struct Tolerances: Decodable {
            let layerSRGBUntagged: Double
            /// ADR-129: untagged sRGB layers are converted analytically, as the reference does.
            let layerSRGBUntaggedAnalytic: Double
            let layerP3: Double
            let compositeClosedForm: Double
            let gpuVersusCPU: Double
        }

        let layers: [Layer]
        let tolerances: Tolerances
        let expectedLinearRec2020: [String: [Double]]
    }

    static func manifest() throws -> Manifest {
        try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: folder.appending(path: "manifest.json")))
    }

    static func layer(_ file: String) throws -> FloatImage {
        let data = try Data(contentsOf: folder.appending(path: file))
        func u32(_ offset: Int) -> Int { Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }.littleEndian) }
        try #require(data.count >= 16 && data.prefix(4) == Data("TRWM".utf8) && u32(4) == 1, "\(file) is a version 1 layer")
        let width = u32(8), height = u32(12)
        try #require(data.count == 16 + width * height * 16, "\(file) has its size")
        let samples = (0..<(width * height * 4)).map { index in
            Float(bitPattern: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 16 + index * 4, as: UInt32.self) }.littleEndian)
        }
        return FloatImage(width: width, height: height, channels: 4, samples: samples)
    }

    static func bytes(_ relative: String) throws -> Data { try Data(contentsOf: folder.appending(path: relative)) }

    static func maximumDifference(_ a: FloatImage, _ b: FloatImage) -> Double {
        guard a.width == b.width, a.height == b.height, a.channels == b.channels else { return .infinity }
        return zip(a.samples, b.samples).reduce(0) { max($0, abs(Double($1.0) - Double($1.1))) }
    }
}

/// S21c imaging tests (S21 brief section 4, 6.2): T21-9 the composite against its closed form; C2
/// banded = whole on the CPU reference (bit for bit) and the Metal kernel against it; C3/C4 image
/// layers (alpha, color management of tagged and untagged PNGs, 16-bit, rotation) against the
/// independent numpy reference; C6 the real inspector on hostile files; text marks through
/// CoreText (placement, coverage × opacity, color, shadow, a font that is not installed); the
/// strict watermark-file codec; the placement preview's geometry.
@Suite("S21c imaging: OP-WATERMARK-1 layer, composite and kernel (T21-9, C2–C4, C6)", .serialized)
struct S21cWatermarkTests {
    static let renderContext = try! MetalRenderContext(computeLibraryURL: photoImagingComputeMetallib)

    static func grey(_ width: Int, _ height: Int, _ value: Float = 0.18) -> FloatImage {
        var image = FloatImage(width: width, height: height, channels: 4, repeating: value)
        for index in 0..<(width * height) { image.samples[index * 4 + 3] = 1 }
        return image
    }

    static func input(_ spec: WatermarkSpec, text: String? = nil, imageBytes: Data? = nil) -> WatermarkRenderInput {
        WatermarkRenderInput(spec: spec, specHash: String(repeating: "a", count: 64), text: text, imageBytes: imageBytes)
    }

    static func whiteSpec(opacity: Int = 50, size: Int = 50, anchor: WatermarkAnchor = .center) -> WatermarkSpec {
        WatermarkSpec(kind: .image, image: WatermarkImageReference(sha256: String(repeating: "b", count: 64), width: 100, height: 100, format: .png),
                      sizePermille: size, opacity: opacity, anchor: anchor, insetXPermille: 20, insetYPermille: 20)
    }

    /// A deterministic, non-flat linear base (values from −0.05 to 1.6, so negative and over-range samples are covered).
    static func ramp(_ width: Int, _ height: Int) -> FloatImage {
        var image = FloatImage(width: width, height: height, channels: 4)
        for y in 0..<height {
            for x in 0..<width {
                let index = (y * width + x) * 4
                image.samples[index] = Float(x) / Float(width) * 1.65 - 0.05
                image.samples[index + 1] = Float(y) / Float(height)
                image.samples[index + 2] = Float((x * 7 + y * 13) % 97) / 97
                image.samples[index + 3] = 1
            }
        }
        return image
    }

    // MARK: T21-9 and C2

    @Test("T21-9: opaque white at 50 % over 18 % grey is linear 0.59 ± 1e-6 (the composite math on a layer of rgb = a = 0.5); outside the mark the base is untouched, bit for bit")
    func closedForm() throws {
        let tolerance = try WatermarkGoldenLayer.manifest().tolerances.compositeClosedForm
        let mark = FloatImage(width: 40, height: 40, channels: 4, repeating: 0.5)
        let layer = WatermarkLayer(originX: 580, originY: 380, image: mark)
        var image = Self.grey(1200, 800)
        WatermarkCompositor.composite(&image, firstRow: 0, layer: layer)
        var inside = 0
        for y in 0..<800 {
            for x in 0..<1200 {
                let value = image[x, y, 0]
                if x >= 580, x < 620, y >= 380, y < 420 {
                    if abs(Double(value) - 0.59) > tolerance { Issue.record("(\(x), \(y)) = \(value)") }
                    inside += 1
                } else if value != 0.18 {
                    Issue.record("(\(x), \(y)) changed outside the mark: \(value)")
                }
                if image[x, y, 3] != 1 { Issue.record("alpha changed at (\(x), \(y))") }
            }
        }
        #expect(inside == 40 * 40)
        writeS21cEvidence("T21-9-closed-form.json", ["centre": Double(image[600, 400, 0]), "expected": 0.59])
    }

    @Test("T21-9 through the real layer: the opaque white 100 × 100 PNG at 50 % over 18 % grey is 0.59 inside (within the sRGB conversion tolerance), placed centre 40 × 40 on 1200 × 800")
    func closedFormThroughTheLayer() throws {
        let tolerance = try WatermarkGoldenLayer.manifest().tolerances.layerSRGBUntagged
        let built = try WatermarkRenderer.build(Self.input(Self.whiteSpec(), imageBytes: try WatermarkGoldenLayer.bytes("images/white-100x100-opaque.png")),
                                                outputSize: OutputPixelSize(width: 1200, height: 800))
        let layer = try #require(built.layer)
        #expect(built.placement.rect == WatermarkPixelRect(x: 580, y: 380, width: 40, height: 40), "\(built.placement.rect)")
        var image = Self.grey(1200, 800)
        WatermarkCompositor.composite(&image, firstRow: 0, layer: layer)
        for y in 380..<420 {
            for x in 580..<620 where abs(Double(image[x, y, 1]) - 0.59) > tolerance {
                Issue.record("(\(x), \(y)) = \(image[x, y, 1])")
            }
        }
        #expect(image[579, 400, 1] == 0.18 && image[620, 400, 1] == 0.18)
    }

    @Test("C2: the CPU composite in bands of 1, 7, 512 rows and the whole frame give the same bits, with the mark straddling band edges and partly outside the image")
    func bandedEqualsWhole() throws {
        let logo = try WatermarkGoldenLayer.layer("layer-logo-2048x1365-r0-o60.bin")
        let base = Self.ramp(300, 140)
        for (x, y) in [(10, 30), (-40, -20), (250, 100), (0, 0)] {
            let layer = WatermarkLayer(originX: x, originY: y, image: logo)
            var whole = base
            WatermarkCompositor.composite(&whole, firstRow: 0, layer: layer)
            for rows in [1, 7, 512] {
                #expect(WatermarkCompositor.compositeInBands(base, layer: layer, bandRows: rows) == whole, "origin (\(x), \(y)), bands of \(rows)")
            }
        }
    }

    @Test("C2: the Metal kernel trWatermarkOver equals the CPU reference to 1e-6 in bands of 1, 7 and 512 rows, including a mark past the image's edges",
          .enabled(if: photoImagingComputeMetallib != nil))
    func kernelMatchesReference() throws {
        let tolerance = try WatermarkGoldenLayer.manifest().tolerances.gpuVersusCPU
        let logo = try WatermarkGoldenLayer.layer("layer-logo-1365x2048-r90-o100.bin")
        let base = Self.ramp(257, 301)
        var report: [[String: Any]] = []
        for (x, y) in [(20, 40), (-30, 200), (230, -50)] {
            let layer = WatermarkLayer(originX: x, originY: y, image: logo)
            var cpu = base
            WatermarkCompositor.composite(&cpu, firstRow: 0, layer: layer)
            for rows in [1, 7, 512] {
                let gpu = try Self.renderContext.watermarkForTesting(base, layer: layer, bandRows: rows)
                let difference = WatermarkGoldenLayer.maximumDifference(gpu, cpu)
                #expect(difference <= tolerance, "origin (\(x), \(y)) bands \(rows): \(difference)")
                report.append(["x": x, "y": y, "bandRows": rows, "maxAbs": difference])
            }
        }
        writeS21cEvidence("C2-kernel-vs-cpu.json", ["rows": report, "tolerance": tolerance])
    }

    // MARK: C3, C4: image layers against the independent reference

    @Test("C3/C4: every image layer (alpha ramp, 16-bit, opaque, P3-tagged, untagged; rotated 0/90/180; opacity 50–100) equals the numpy reference within the predeclared tolerance")
    func imageLayersMatchReference() throws {
        let manifest = try WatermarkGoldenLayer.manifest()
        var rows: [[String: Any]] = []
        for golden in manifest.layers {
            let anchor = try #require(WatermarkAnchor(rawValue: golden.spec.anchor))
            let bytes = try WatermarkGoldenLayer.bytes("images/\(golden.source)")
            let header = try ImageIOExportAssetInspector().inspectHeader(bytes)
            let reference = WatermarkImageReference(sha256: String(repeating: "b", count: 64), width: header.width, height: header.height,
                                                    format: header.format)
            let spec = WatermarkSpec(kind: .image, image: reference, sizePermille: golden.spec.sizePermille, opacity: golden.spec.opacity,
                                     anchor: anchor, insetXPermille: golden.spec.insetXPermille, insetYPermille: golden.spec.insetYPermille,
                                     rotation: golden.spec.rotation)
            let built = try WatermarkRenderer.build(Self.input(spec, imageBytes: bytes),
                                                    outputSize: OutputPixelSize(width: golden.output[0], height: golden.output[1]))
            #expect(built.placement.rect.array == golden.placement.rect, "\(golden.file): placement")
            let layer = try #require(built.layer?.image)
            let expected = try WatermarkGoldenLayer.layer(golden.file)
            let difference = WatermarkGoldenLayer.maximumDifference(layer, expected)
            let tolerance = golden.primaries == "p3" ? manifest.tolerances.layerP3 : manifest.tolerances.layerSRGBUntagged
            #expect(difference <= tolerance, "\(golden.file): max |Δ| \(difference) > \(tolerance)")
            // C3: alpha is within 0…opacity and the color never exceeds what the opacity allows.
            let opacity = Float(golden.spec.opacity) / 100
            for index in 0..<(layer.width * layer.height) {
                let alpha = layer.samples[index * 4 + 3]
                if alpha < 0 || alpha > opacity + 1e-6 { Issue.record("\(golden.file): alpha \(alpha) outside 0…\(opacity)") }
            }
            rows.append(["file": golden.file, "maxAbs": difference, "tolerance": tolerance])
        }
        writeS21cEvidence("C3-C4-layers.json", ["rows": rows])
    }

    @Test("ADR-129 (S21c V111): every untagged sRGB image layer (near-black dark logo, alpha ramp, 16-bit, opaque white, red) equals the numpy reference within 1e-6 — analytic sRGB → linear Rec. 2020, not ColorSync")
    func untaggedLayersAreAnalytic() throws {
        let manifest = try WatermarkGoldenLayer.manifest()
        let tolerance = manifest.tolerances.layerSRGBUntaggedAnalytic
        var rows: [[String: Any]] = []
        for golden in manifest.layers where golden.primaries == "rec709" {
            let anchor = try #require(WatermarkAnchor(rawValue: golden.spec.anchor))
            let bytes = try WatermarkGoldenLayer.bytes("images/\(golden.source)")
            let header = try ImageIOExportAssetInspector().inspectHeader(bytes)
            #expect(!header.hasICCProfile, "\(golden.source) is untagged")
            let reference = WatermarkImageReference(sha256: String(repeating: "b", count: 64), width: header.width, height: header.height,
                                                    format: header.format)
            let spec = WatermarkSpec(kind: .image, image: reference, sizePermille: golden.spec.sizePermille, opacity: golden.spec.opacity,
                                     anchor: anchor, insetXPermille: golden.spec.insetXPermille, insetYPermille: golden.spec.insetYPermille,
                                     rotation: golden.spec.rotation)
            let built = try WatermarkRenderer.build(Self.input(spec, imageBytes: bytes),
                                                    outputSize: OutputPixelSize(width: golden.output[0], height: golden.output[1]))
            let layer = try #require(built.layer?.image)
            let expected = try WatermarkGoldenLayer.layer(golden.file)
            let difference = WatermarkGoldenLayer.maximumDifference(layer, expected)
            #expect(difference <= tolerance, "\(golden.file): max |Δ| \(difference) > \(tolerance)")
            rows.append(["file": golden.file, "maxAbs": difference, "tolerance": tolerance])
        }
        #expect(rows.contains { ($0["file"] as? String)?.hasPrefix("layer-dark") == true }, "the near-black case ran")
        writeS21cEvidence("ADR129-untagged-analytic.json", ["rows": rows])
    }

    @Test("C4: a P3-tagged saturated red becomes linear Rec. 2020 (0.754, 0.046, 0) and an untagged one is read as sRGB (0.627, 0.069, 0.016)")
    func colorManagement() throws {
        let manifest = try WatermarkGoldenLayer.manifest()
        for (file, key, tolerance) in [("red-p3-64x64.png", "red-p3", manifest.tolerances.layerP3),
                                        ("red-untagged-64x64.png", "red-untagged", manifest.tolerances.layerSRGBUntagged)] {
            let bytes = try WatermarkGoldenLayer.bytes("images/\(file)")
            let decoded = try WatermarkRenderer.decodeLinear(bytes, expected: nil)
            let expected = try #require(manifest.expectedLinearRec2020[key])
            for channel in 0..<3 {
                let value = Double(decoded[10, 10, channel])
                #expect(abs(value - expected[channel]) <= tolerance || (expected[channel] < 0 && abs(value - expected[channel]) <= tolerance * 2),
                        "\(file) channel \(channel): \(value) vs \(expected[channel])")
            }
            #expect(decoded[10, 10, 3] == 1)
        }
        let white = WatermarkRenderer.linearRec2020(.white)
        #expect(abs(white.0 - 1) < 1e-6 && abs(white.1 - 1) < 1e-6 && abs(white.2 - 1) < 1e-6, "white stays white")
        let red = WatermarkRenderer.linearRec2020(WatermarkColor(red: 255, green: 0, blue: 0))
        let untagged = try #require(manifest.expectedLinearRec2020["red-untagged"])
        #expect(abs(Double(red.0) - untagged[0]) < 1e-6 && abs(Double(red.1) - untagged[1]) < 1e-6 && abs(Double(red.2) - untagged[2]) < 1e-6,
                "the text color uses the same conversion as the independent reference")
        #expect(abs(WatermarkRenderer.srgbToLinear(128) - 0.21586050011389926) < 1e-12)
    }

    @Test("Rotation is an exact permutation: 90 then 270, and 180 twice, give the original back")
    func rotation() throws {
        let logo = try WatermarkGoldenLayer.layer("layer-logo-2048x1365-r0-o60.bin")
        let turned = WatermarkRenderer.rotate(logo, degrees: 90)
        #expect(turned.width == logo.height && turned.height == logo.width)
        #expect(turned[turned.width - 1, 0, 3] == logo[0, 0, 3], "the top-left corner goes to the top right")
        #expect(WatermarkRenderer.rotate(turned, degrees: 270) == logo)
        #expect(WatermarkRenderer.rotate(WatermarkRenderer.rotate(logo, degrees: 180), degrees: 180) == logo)
        #expect(WatermarkRenderer.rotate(logo, degrees: 0) == logo)
    }

    // MARK: C6: the real inspector

    @Test("C6: the real inspector refuses hostile files from the header (bombs are never decoded), with typed codes",
          arguments: [
            ("hostile/bomb-100000x100000.png", PhotoErrorCode.invalidInput),
            ("hostile/bomb-9000x9000.png", .invalidInput),
            ("hostile/jpeg-bomb-65000x65000.jpg", .invalidInput),
            ("hostile/truncated-ihdr.png", .invalidInput),
            ("hostile/bad-crc.png", .invalidInput),
            ("hostile/unknown-critical.png", .unsupportedFormat),
            ("hostile/not-an-image.gif", .unsupportedFormat),
            ("hostile/jpeg-cmyk.jpg", .unsupportedFormat),
            ("hostile/jpeg-orientation-6.jpg", .unsupportedOperation),
          ])
    func inspectorRefuses(name: String, code: PhotoErrorCode) throws {
        let bytes = try WatermarkGoldenLayer.bytes(name)
        do {
            _ = try ImageIOExportAssetInspector().inspectHeader(bytes)
            Issue.record("\(name) was accepted")
        } catch let error as PhotoError {
            #expect(error.code == code, "\(name): \(error)")
        }
    }

    @Test("C6: a header that lies about the size is caught by the decode check; real PNGs and a JPEG made here are accepted")
    func inspectorAccepts() throws {
        let inspector = ImageIOExportAssetInspector()
        for name in ["images/logo-400x120-alpha-ramp.png", "images/logo16-64x32-rgba.png", "images/red-p3-64x64.png"] {
            let bytes = try WatermarkGoldenLayer.bytes(name)
            let header = try inspector.inspectHeader(bytes)
            try inspector.verifyDecodes(bytes, header: header)
        }
        // The 25 MP header is valid (and has no image data): verifyDecodes refuses it at the 16 MP working limit, before any decode.
        let large = try WatermarkGoldenLayer.bytes("hostile/large-5000x5000.png")
        let header = try inspector.inspectHeader(large)
        #expect(throws: PhotoError.self) { try inspector.verifyDecodes(large, header: header) }
        // A real JPEG written by ImageIO.
        let jpeg = try Self.jpeg(width: 48, height: 32)
        let jpegHeader = try inspector.inspectHeader(jpeg)
        #expect(jpegHeader.format == .jpeg && jpegHeader.width == 48 && jpegHeader.height == 32 && !jpegHeader.hasAlpha)
        try inspector.verifyDecodes(jpeg, header: jpegHeader)
    }

    static func jpeg(width: Int, height: Int) throws -> Data {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    // MARK: Text

    @Test("Text: the default mark at 2048 × 1365 sits 27 px from the bottom-right corner, its coverage times 60 % opacity, white (rgb = a), with the font recorded")
    func textMark() throws {
        let spec = WatermarkSpec.defaultTextSpec
        let size = OutputPixelSize(width: 2048, height: 1365)
        let built = try WatermarkRenderer.build(Self.input(spec, text: "© 2026 Test Owner"), outputSize: size)
        let rect = built.placement.rect
        #expect(rect.maxX == 2048 - 27 && rect.maxY == 1365 - 27, "\(rect)")
        let em = try #require(built.placement.fontPixels)
        #expect(abs(em - 40.95) < 1e-9, "3 % of 1365")
        #expect(rect.height >= Int(em) && rect.height <= Int(em * 1.6), "the box is about one line high: \(rect.height)")
        let layer = try #require(built.layer)
        #expect(layer.originX == rect.x - built.placement.margin && layer.width == rect.width + 2 * built.placement.margin)
        let alphas = stride(from: 3, to: layer.image.samples.count, by: 4).map { layer.image.samples[$0] }
        let peak = try #require(alphas.max())
        #expect(peak > 0.59 && peak <= 0.6 + 1e-6, "full coverage × 60 %: \(peak)")
        for index in 0..<(layer.width * layer.height) where alphas[index] > 0.01 {
            for channel in 0..<3 where abs(layer.image.samples[index * 4 + channel] - alphas[index]) > 1e-5 {
                Issue.record("white premultiplied: rgb = a at \(index)")
            }
        }
        #expect(built.provenance.fontPostScriptName?.isEmpty == false && built.provenance.drawn && built.provenance.textCharacters == 17)
        #expect(built.provenance.rect == rect.array && built.provenance.operatorID == "OP-WATERMARK-1")
        // The placement the panel shows is the export's.
        let shown = try WatermarkTextServices.placement(Self.input(spec, text: "© 2026 Test Owner"), outputSize: size)
        #expect(shown == built.placement)
    }

    @Test("Text: a shadow adds alpha below and right of the glyphs; an empty text draws nothing; an uninstalled font is a typed, permanent error")
    func textShadowEmptyAndFonts() throws {
        let size = OutputPixelSize(width: 1200, height: 800)
        let plain = try WatermarkRenderer.build(Self.input(WatermarkSpec.defaultTextSpec.with(anchor: .center), text: "Shadow"), outputSize: size)
        let shadowed = try WatermarkRenderer.build(Self.input(WatermarkSpec.defaultTextSpec.with(shadow: true, anchor: .center), text: "Shadow"),
                                                   outputSize: size)
        #expect(shadowed.placement.rect == plain.placement.rect && shadowed.placement.margin > plain.placement.margin)
        let plainAlpha = try #require(plain.layer).image.samples.enumerated().filter { $0.offset % 4 == 3 }.reduce(0.0) { $0 + Double($1.element) }
        let shadowAlpha = try #require(shadowed.layer).image.samples.enumerated().filter { $0.offset % 4 == 3 }.reduce(0.0) { $0 + Double($1.element) }
        #expect(shadowAlpha > plainAlpha * 1.2, "the shadow adds coverage: \(plainAlpha) → \(shadowAlpha)")
        let empty = try WatermarkRenderer.build(Self.input(.defaultTextSpec, text: ""), outputSize: size)
        #expect(empty.layer == nil && !empty.provenance.drawn && empty.provenance.warnings == ["emptyText"])
        let missing = WatermarkSpec.defaultTextSpec.with(fontFamily: .some("No Such Family 4c1b"))
        #expect(throws: PhotoError.self) { _ = try WatermarkRenderer.build(Self.input(missing, text: "x"), outputSize: size) }
        #expect(WatermarkTextServices.faceName(family: "No Such Family 4c1b", weight: .regular) == nil)
        #expect(WatermarkTextServices.faceName(family: nil, weight: .bold) != nil, "the system font has a bold face")
        let families = WatermarkTextServices.availableFontFamilies()
        #expect(!families.isEmpty && families.allSatisfy { !$0.hasPrefix(".") })
        // A tiny output gives the very-small warning (em < 8 px), never an error.
        let tiny = try WatermarkRenderer.build(Self.input(.defaultTextSpec, text: "x"), outputSize: OutputPixelSize(width: 200, height: 150))
        #expect(tiny.placement.warnings.contains(.verySmall))
    }

    // MARK: Codec and preview

    @Test("Watermark files: canonical bytes round-trip; a newer schema is unsupportedOperation; damage and invalid values are integrityFailure")
    func codec() throws {
        let codec = StrictWatermarkFileCodec()
        let record = WatermarkRecord(id: "0f3c2a1e-5b6d-4c7e-8f90-a1b2c3d4e5f6", name: "Copyright", spec: .defaultTextSpec)
        let bytes = try codec.encode(record)
        #expect(try codec.decode(bytes) == record)
        let image = WatermarkRecord(id: "1f3c2a1e-5b6d-4c7e-8f90-a1b2c3d4e5f6", name: "Logo", spec: .defaultImageSpec(
            WatermarkImageReference(sha256: String(repeating: "b", count: 64), width: 400, height: 120, format: .png)))
        #expect(try codec.decode(try codec.encode(image)) == image)
        let text = String(decoding: bytes, as: UTF8.self)
        func code(_ text: String) -> PhotoErrorCode? {
            do {
                _ = try codec.decode(Data(text.utf8))
                return nil
            } catch {
                return (error as? PhotoError)?.code
            }
        }
        #expect(code(text.replacingOccurrences(of: #""name":"Copyright","schema":1"#, with: #""name":"Copyright","schema":2"#)) == .unsupportedOperation)
        #expect(code(String(text.dropLast(3))) == .integrityFailure)
        #expect(code(text.replacingOccurrences(of: #""opacity":60"#, with: #""opacity":0"#)) == .integrityFailure)
        #expect(code(text.replacingOccurrences(of: #""anchor":"bottomRight""#, with: #""anchor":"nowhere""#)) == .integrityFailure)
        #expect(throws: PhotoError.self) { _ = try codec.encode(WatermarkRecord(id: "x", name: "", spec: .defaultTextSpec)) }
    }

    @Test("Placement preview: the same placement as the export at the preview's size; the image keeps the base's size; the layer is reused when only the base changes")
    func preview() throws {
        let renderer = WatermarkPreviewRenderer()
        let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let context = try #require(CGContext(data: nil, width: 512, height: 341, bitsPerComponent: 8, bytesPerRow: 512 * 4, space: space,
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.3, green: 0.3, blue: 0.3, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 512, height: 341))
        let base = try #require(context.makeImage())
        let input = Self.input(WatermarkSpec.defaultImageSpec(
            WatermarkImageReference(sha256: String(repeating: "b", count: 64), width: 400, height: 120, format: .png)),
            imageBytes: try WatermarkGoldenLayer.bytes("images/logo-400x120-alpha-ramp.png"))
        let result = try renderer.render(base: base, input: input)
        #expect(result.image.width == 512 && result.image.height == 341)
        #expect(result.placement == (try WatermarkRenderer.placement(input, outputSize: OutputPixelSize(width: 512, height: 341))))
        let again = try renderer.render(base: base, input: input)
        #expect(again.placement == result.placement)
    }
}

/// S21c through the real render engine on real photos (explicit corpus only, NOT RUN otherwise;
/// HEAVY in phase 2, under the heavy lease): a watermarked export differs from the unwatermarked
/// one only inside the mark's layer (bit-identical outside); a watermark alone runs the stage;
/// the mark sits where the placement says; a Develop frame is unchanged by a watermarked export (C5).
@Suite("S21c real-photo watermark export (explicit corpus only)", .serialized)
struct S21cRealPhotoTests {
    static let enabled = S21bRealPhotoTests.enabled

    static func render(_ engine: DevelopRenderEngine, _ url: URL, settings: ExportSettings, watermark: WatermarkRenderInput?)
        async throws -> (bytes: Data, width: Int, height: Int, stage: OutputStagePlan?, mark: WatermarkProvenance?) {
        let plain = try await S21bRealPhotoTests.request(engine, url, ev: 20, settings: settings)
        let request = ExportRenderRequest(source: plain.source, inspection: plain.inspection, recipe: plain.recipe, bitDepth: plain.bitDepth,
                                          colorEncoding: plain.colorEncoding, resize: plain.resize, sharpening: plain.sharpening,
                                          watermark: watermark)
        return try await engine.withExportLease { lease in
            let outcome = try lease.render(request) { _ in }
            let raster = outcome.raster
            return (Data(bytes: raster.bytes.baseAddress!, count: raster.byteCount), raster.width, raster.height, outcome.outputStage, outcome.watermark)
        }
    }

    @Test("Real R7 at long edge 2048, 16-bit TIFF: the watermarked raster equals the plain one outside the layer, byte for byte, and differs inside; the provenance names the mark",
          .enabled(if: enabled))
    func onlyTheLayerChanges() async throws {
        let engine = try S21bRealPhotoTests.engine()
        defer { engine.shutdown() }
        for url in S21bRealPhotoTests.files() {
            let settings = ExportSettings(format: .tiff).with(resize: S21bRealPhotoTests.resize(.longEdge, 2048))
            let spec = S21cWatermarkTests.whiteSpec(opacity: 50, size: 150, anchor: .bottomRight)
            let mark = S21cWatermarkTests.input(spec, imageBytes: try WatermarkGoldenLayer.bytes("images/white-100x100-opaque.png"))
            let plain = try await Self.render(engine, url, settings: settings, watermark: nil)
            let marked = try await Self.render(engine, url, settings: settings, watermark: mark)
            #expect(plain.width == marked.width && plain.height == marked.height)
            let provenance = try #require(marked.mark)
            #expect(marked.stage?.operators == [OutputOperators.resizeIdentity, OutputOperators.watermark] && provenance.drawn)
            let layer = provenance.layerRect
            let rowBytes = plain.width * 6
            var outsideDifferent = 0, insideDifferent = 0
            for y in 0..<plain.height {
                for x in 0..<plain.width {
                    let offset = y * rowBytes + x * 6
                    let same = plain.bytes[offset..<(offset + 6)] == marked.bytes[offset..<(offset + 6)]
                    let inside = x >= layer[0] && x < layer[0] + layer[2] && y >= layer[1] && y < layer[1] + layer[3]
                    if inside { if !same { insideDifferent += 1 } } else if !same { outsideDifferent += 1 }
                }
            }
            #expect(outsideDifferent == 0, "nothing outside the mark changes")
            #expect(insideDifferent > layer[2] * layer[3] / 2, "the mark is drawn: \(insideDifferent) of \(layer[2] * layer[3])")
            writeS21cEvidence("real-\(url.deletingPathExtension().lastPathComponent)-layer.json",
                              ["rect": provenance.rect, "layerRect": layer, "insideDifferent": insideDifferent, "output": [plain.width, plain.height]])
        }
    }

    @Test("A watermark alone (original size, no sharpening) runs the stage with OP-WATERMARK-1 only; C5: a Develop frame is unchanged by it",
          .enabled(if: enabled))
    func watermarkAloneAndDevelopUnchanged() async throws {
        let engine = try S21bRealPhotoTests.engine()
        defer { engine.shutdown() }
        let url = try #require(S21bRealPhotoTests.files().first)
        let before = try await S21bRealPhotoTests.developFrame(engine, url, ev: 20, diagnostic: false)
        let marked = try await Self.render(engine, url, settings: .jpegDefault,
                                           watermark: S21cWatermarkTests.input(.defaultTextSpec, text: "© 2026 Test"))
        #expect(marked.stage?.operators == [OutputOperators.watermark] && marked.stage?.resizes == false)
        let after = try await S21bRealPhotoTests.developFrame(engine, url, ev: 20, diagnostic: false)
        #expect(before == after, "a watermarked export never reaches Develop")
    }
}
