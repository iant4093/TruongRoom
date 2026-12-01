import CoreImage
import Foundation
import Metal
import Testing
import PhotoDomain
@testable import PhotoImaging

/// The kernel library built by Scripts/compile-metal.sh (test-unit.sh passes its path).
let photoImagingMetallib: URL? = ProcessInfo.processInfo.environment["TR_PHOTOIMAGING_METALLIB"].flatMap {
    $0.isEmpty ? nil : URL(fileURLWithPath: $0)
}
/// The compute kernel library compile-metal.sh writes next to it.
let photoImagingComputeMetallib: URL? = photoImagingMetallib?.deletingLastPathComponent().appending(path: "PhotoImagingCompute.metallib")
let s04Evidence: URL? = ProcessInfo.processInfo.environment["TR_S04_EVIDENCE"].flatMap {
    $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
}

/// Writes a JSON evidence file when `--s04-evidence` was given.
func writeS04Evidence(_ name: String, _ object: Any) {
    guard let s04Evidence, JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
    try? FileManager.default.createDirectory(at: s04Evidence, withIntermediateDirectories: true)
    try? data.write(to: s04Evidence.appending(path: name))
}

/// Float and half pixel helpers for exact GPU comparisons.
enum Pixels {
    static func image(_ rgba: [Float], width: Int, colorSpace: CGColorSpace?) -> CIImage {
        let data = rgba.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: width * 16, size: CGSize(width: width, height: rgba.count / 4 / width),
                       format: .RGBAf, colorSpace: colorSpace)
    }

    static func halfImage(_ rgba: [Float], width: Int, colorSpace: CGColorSpace?) -> CIImage {
        let half = rgba.map { Float16($0) }
        let data = half.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: width * 8, size: CGSize(width: width, height: rgba.count / 4 / width),
                       format: .RGBAh, colorSpace: colorSpace)
    }

    static func renderFloat(_ image: CIImage, context: CIContext, width: Int, height: Int = 1, colorSpace: CGColorSpace?) -> [Float] {
        var out = [Float](repeating: .nan, count: width * height * 4)
        out.withUnsafeMutableBytes { raw in
            context.render(image, toBitmap: raw.baseAddress!, rowBytes: width * 16,
                           bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBAf, colorSpace: colorSpace)
        }
        return out
    }

    static func renderHalf(_ image: CIImage, context: CIContext, width: Int, height: Int = 1, colorSpace: CGColorSpace?) -> [Float16] {
        var out = [Float16](repeating: .nan, count: width * height * 4)
        out.withUnsafeMutableBytes { raw in
            context.render(image, toBitmap: raw.baseAddress!, rowBytes: width * 8,
                           bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBAh, colorSpace: colorSpace)
        }
        return out
    }
}

@Suite("S04 imaging: exact exposure (B1–B4) and the clipping kernel (DIAG-03)", .serialized)
struct S04ExposureAndKernelTests {
    static let renderContext = try! MetalRenderContext(computeLibraryURL: photoImagingComputeMetallib)
    /// Float32 working format, linear Rec.2020 working space: the exact-arithmetic check.
    static let floatContext = CIContext(mtlCommandQueue: renderContext.queue, options: [
        .workingColorSpace: WorkingSpaces.linearRec2020, .workingFormat: CIFormat.RGBAf, .cacheIntermediates: false,
    ])
    /// No color management at all (kernel boundary fixtures).
    static let rawContext = CIContext(mtlCommandQueue: renderContext.queue, options: [
        .workingColorSpace: NSNull(), .workingFormat: CIFormat.RGBAf, .cacheIntermediates: false,
    ])

    static let evs: [Double] = [-5, -1, -0.37, -0.01, 0, 0.01, 0.37, 1, 5]
    static let values: [Float] = [-0.125, -0.0, 0, 0x1p-24, 0.18, 1, 4, 2047]
    static let alphas: [Float] = [1, 0.5, 0]

    /// Premultiplied test pixels: every value × every alpha (color = value × alpha).
    static func pixels() -> [Float] {
        var rgba: [Float] = []
        for alpha in alphas {
            for value in values {
                rgba += [value * alpha, value * alpha * 0.5, -value * alpha, alpha]
            }
        }
        return rgba
    }

    @Test("B1: RGB × Float(exp2(EV)) bit-exact in float32; alpha bitwise unchanged; negatives and >1 kept")
    func exactExposure() throws {
        let input = Self.pixels()
        let width = input.count / 4
        var report: [[String: Any]] = []
        for ev in Self.evs {
            let exposure = try ExposureValue(validating: ev)
            let scale = exposure.linearScale
            let image = Pixels.image(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
            let output = Pixels.renderFloat(DevelopGraph.apply(exposure: exposure, to: image), context: Self.floatContext,
                                            width: width, colorSpace: WorkingSpaces.linearRec2020)
            var mismatches = 0
            for index in stride(from: 0, to: input.count, by: 4) {
                for channel in 0..<3 {
                    let expected = input[index + channel] * scale
                    if output[index + channel] != expected { mismatches += 1 }
                }
                #expect(output[index + 3].bitPattern == input[index + 3].bitPattern, "alpha at \(index / 4), EV \(ev)")
            }
            #expect(mismatches == 0, "EV \(ev): \(mismatches) channel values differ from Float(in) × Float(exp2(EV))")
            report.append(["ev": ev, "scale": Double(scale), "mismatches": mismatches])
        }
        writeS04Evidence("B1-exact-exposure.json", ["cases": report, "execution": DevelopGraph.ExposureExecution.colorMatrix.rawValue])
    }

    /// B1 storage clause, as predeclared: "≤ ½ ulp(half) after RGBA16Float storage", on the
    /// app's storage path (`MetalRenderContext.renderGraph` into a surface texture).
    /// History: the first phase-2 run measured Core Image's own float→half write rounding
    /// toward zero (0.993 ulp, 118 misses: FAIL, kept as B1-half-storage-before-fix.json);
    /// the storage path now converts explicitly with round-to-nearest-even. Core Image's own
    /// bitmap readback (`.RGBAh`) is still measured for the record, not asserted.
    @Test("B1: after RGBA16Float storage every value is within ½ ulp(half) of the float32 result; +5 EV × 2047 stays finite")
    func halfStorage() async throws {
        let input = Self.pixels()
        let width = input.count / 4
        var worstBitmapULPs: Float = 0
        var worstTextureULPs: Float = 0
        var halfULPMisses = 0
        var compared = 0
        for ev in Self.evs {
            let exposure = try ExposureValue(validating: ev)
            let image = Pixels.image(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
            let applied = DevelopGraph.apply(exposure: exposure, to: image)
            let texture = try Self.renderContext.makeSurfaceTexture(width: width, height: 1)
            _ = try await Self.renderContext.renderGraph(applied, from: CGRect(x: 0, y: 0, width: width, height: 1), into: texture,
                                                         colorSpace: WorkingSpaces.linearRec2020, clamped: false)
            let output = readTexture(texture)
            let bitmap = Pixels.renderHalf(applied, context: Self.floatContext, width: width, colorSpace: WorkingSpaces.linearRec2020)
            for index in 0..<input.count where index % 4 != 3 {
                let expected = input[index] * exposure.linearScale
                let stored = Float(output[index])
                #expect(stored.isFinite, "EV \(ev): \(expected) overflowed half")
                let halfULP = Float(Float16(expected).ulp)
                let error = abs(stored - expected)
                compared += 1
                #expect(error <= halfULP / 2 + Float.leastNonzeroMagnitude, "EV \(ev) value \(expected) stored \(stored)")
                if error > halfULP / 2 + Float.leastNonzeroMagnitude { halfULPMisses += 1 }
                if halfULP > 0 {
                    worstTextureULPs = max(worstTextureULPs, error / halfULP)
                    worstBitmapULPs = max(worstBitmapULPs, abs(Float(bitmap[index]) - expected) / halfULP)
                }
            }
        }
        writeS04Evidence("B1-half-storage.json", [
            "compared": compared, "predeclaredHalfULPMisses": halfULPMisses, "textureWorstULPs": Double(worstTextureULPs),
            "assertion": "<= 1/2 ulp(half) (predeclared)",
            "storagePath": "Core Image → RGBA32Float strip → Metal half4(float4) round-to-nearest-even → RGBA16Float",
            "coreImageBitmapReadbackWorstULPs": Double(worstBitmapULPs),
            "beforeFix": "B1-half-storage-before-fix.json (Core Image's own half write: round toward zero, 0.993 ulp, 118 misses)",
        ])
    }

    /// The half-rounding storage path renders in strips (≤ 64 MiB of RGBA32Float each):
    /// every row must land at its own place, including a shorter final strip, for whole
    /// renders and for a band written at an offset into a larger surface. (Run 4 showed a
    /// final strip landing at the wrong rows; these tests failed before that fix.)
    @Test("Storage strips: multi-strip renders and offset bands put every row in place")
    func stripGeometry() async throws {
        let width = 4096 // 1024 rows per 64 MiB strip
        func rows(_ height: Int) -> [Float] {
            var rgba = [Float](repeating: 1, count: width * height * 4)
            for y in 0..<height {
                for x in 0..<width {
                    let index = (y * width + x) * 4
                    rgba[index] = Float(y) / 1024     // exact in half for y < 2048
                    rgba[index + 1] = Float(x % 512) / 512
                    rgba[index + 2] = 0.25
                }
            }
            return rgba
        }
        func mismatches(_ texture: any MTLTexture, expected: [Float], rows range: Range<Int>, sourceRowOffset: Int = 0) -> Int {
            let stored = readTexture(texture)
            var bad = 0
            for y in range {
                for x in stride(from: 0, to: width, by: 7) {
                    let index = (y * texture.width + x) * 4
                    let source = ((y + sourceRowOffset) * width + x) * 4
                    for channel in 0..<3 where Float(stored[index + channel]) != Float(Float16(expected[source + channel])) { bad += 1 }
                }
            }
            return bad
        }
        // 1. A whole render of 1100 rows: strips of 1024 and 76 rows.
        let tall = rows(1100)
        let image = Pixels.image(tall, width: width, colorSpace: WorkingSpaces.linearRec2020)
        let texture = try Self.renderContext.makeSurfaceTexture(width: width, height: 1100)
        _ = try await Self.renderContext.renderGraph(image, from: CGRect(x: 0, y: 0, width: width, height: 1100), into: texture,
                                                     colorSpace: WorkingSpaces.linearRec2020, clamped: false)
        #expect(mismatches(texture, expected: tall, rows: 0..<1100) == 0, "whole render, final short strip")
        // 2. An 1100-row band at rows 100..<1200 of a 1300-row image, into a 1300-row region surface.
        let full = rows(1300)
        let fullImage = Pixels.image(full, width: width, colorSpace: WorkingSpaces.linearRec2020)
        let region = try Self.renderContext.makeSurfaceTexture(width: width, height: 1300)
        try Self.renderContext.renderBand(fullImage, imageHeight: 1300, band: PixelRect(x: 0, y: 100, width: width, height: 1100),
                                          region: PixelRect(x: 0, y: 0, width: width, height: 1300), into: region)
        #expect(mismatches(region, expected: full, rows: 100..<1200) == 0, "offset band, final short strip")
    }

    @Test("Compute library missing or invalid: renders fail with a typed, permanent error (no runtime compilation, no crash)")
    func computeLibraryUnavailable() async throws {
        for url in [nil, URL(fileURLWithPath: "/nonexistent/PhotoImagingCompute.metallib")] as [URL?] {
            let context = try MetalRenderContext(computeLibraryURL: url)
            #expect(context.computeUnavailable?.code == .resourceUnavailable)
            #expect(context.computeUnavailable?.retryability == .permanent)
            let texture = try context.makeSurfaceTexture(width: 4, height: 4)
            let image = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))
            await #expect(throws: PhotoError.self) {
                _ = try await context.renderGraph(image, from: CGRect(x: 0, y: 0, width: 4, height: 4), into: texture,
                                                  colorSpace: WorkingSpaces.linearRec2020, clamped: false)
            }
            #expect(throws: PhotoError.self) { try context.renderProvider(image, into: texture) }
            do {
                _ = try await context.renderGraph(image, from: CGRect(x: 0, y: 0, width: 4, height: 4), into: texture,
                                                  colorSpace: WorkingSpaces.linearRec2020, clamped: false)
            } catch let error as PhotoError {
                #expect(error.retryability == .permanent, "not retried in a loop: \(error)")
            }
        }
    }

    @Test("B1: the kernel fallback path gives the same exact result as CIColorMatrix")
    func kernelFallbackMatches() throws {
        let url = try #require(photoImagingMetallib, "run through Scripts/test-unit.sh (it builds PhotoImaging.metallib)")
        let kernels = try PhotoImagingKernels(metallibURL: url)
        let input = Self.pixels()
        let width = input.count / 4
        for ev in Self.evs where ev != 0 {
            let exposure = try ExposureValue(validating: ev)
            let image = Pixels.image(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
            let matrix = Pixels.renderFloat(DevelopGraph.apply(exposure: exposure, to: image), context: Self.floatContext, width: width, colorSpace: WorkingSpaces.linearRec2020)
            let kernel = Pixels.renderFloat(DevelopGraph.apply(exposure: exposure, to: image, execution: .kernel, kernels: kernels),
                                            context: Self.floatContext, width: width, colorSpace: WorkingSpaces.linearRec2020)
            #expect(zip(matrix, kernel).allSatisfy { $0 == $1 || ($0.isNaN && $1.isNaN) }, "EV \(ev)")
        }
    }

    @Test("B2: EV 0 has no exposure node, returns the input image itself, and renders the input bytes unchanged")
    func identity() throws {
        #expect(DevelopGraph.nodes(for: .zero).isEmpty)
        #expect(DevelopGraph.nodes(for: .clamping(hundredths: 1)) == [.exposure(hundredths: 1)])
        let input = Self.pixels().map { Float(Float16($0)) }
        let width = input.count / 4
        let image = Pixels.halfImage(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
        #expect(DevelopGraph.apply(exposure: .zero, to: image) === image)
        let output = Pixels.renderHalf(DevelopGraph.apply(exposure: .zero, to: image), context: Self.renderContext.graphContext,
                                       width: width, colorSpace: WorkingSpaces.linearRec2020)
        let expected = input.map { Float16($0) }
        #expect(zip(output, expected).allSatisfy { $0.bitPattern == $1.bitPattern || ($0 == 0 && $1 == 0) }, "bytes equal (±0 aside)")
    }

    @Test("B4 (informational): CIExposureAdjust versus the exact path; the difference is recorded, not required")
    func exposureAdjustComparison() throws {
        let input = Array(Self.pixels().prefix(Self.values.count * 4)) // the alpha-1 block
        let width = input.count / 4
        var report: [[String: Any]] = []
        for ev in Self.evs where ev != 0 {
            let exposure = try ExposureValue(validating: ev)
            let image = Pixels.image(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
            let ours = Pixels.renderFloat(DevelopGraph.apply(exposure: exposure, to: image), context: Self.floatContext, width: width, colorSpace: WorkingSpaces.linearRec2020)
            let adjust = Pixels.renderFloat(image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: exposure.ev]),
                                            context: Self.floatContext, width: width, colorSpace: WorkingSpaces.linearRec2020)
            var maxRelative: Float = 0
            for (a, b) in zip(ours, adjust) where a != 0 && a.isFinite && b.isFinite {
                maxRelative = max(maxRelative, abs(a - b) / abs(a))
            }
            report.append(["ev": ev, "maxRelativeDifference": Double(maxRelative)])
        }
        writeS04Evidence("B4-exposure-adjust-comparison.json", ["cases": report])
    }

    // MARK: DIAG-03

    struct ClipFixtures: Decodable {
        struct Case: Decodable {
            let name: String
            let precision: String
            let shadow: Bool
            let rgb: [Double]
            let expected: [Double]
        }
        let matrixRec2020ToLinearSRGB: [[Double]]
        let identityCases: [Case]
        let matrixCases: [Case]
    }

    static func loadFixtures() throws -> ClipFixtures {
        let url = repositoryRoot.appending(path: "Tests/Fixtures/diagnostics/clip-fixtures.json")
        return try JSONDecoder().decode(ClipFixtures.self, from: Data(contentsOf: url))
    }

    static let identity: [[Float]] = [[1, 0, 0], [0, 1, 0], [0, 0, 1]]

    @Test("DIAG-03: boundary fixtures below/at/above 1 and 0 (float and half), all eight flag combinations, both modes")
    func clipBoundaries() throws {
        let url = try #require(photoImagingMetallib, "run through Scripts/test-unit.sh (it builds PhotoImaging.metallib)")
        let kernels = try PhotoImagingKernels(metallibURL: url)
        let fixtures = try Self.loadFixtures()
        #expect(fixtures.identityCases.count >= 40)
        var failures: [String] = []
        for testCase in fixtures.identityCases {
            let rgba = testCase.rgb.map(Float.init) + [1]
            let image = testCase.precision == "half"
                ? Pixels.halfImage(rgba, width: 1, colorSpace: nil) : Pixels.image(rgba, width: 1, colorSpace: nil)
            let rows = Self.identity.map { CIVector(x: CGFloat($0[0]), y: CGFloat($0[1]), z: CGFloat($0[2]), w: 0) }
            let flags = try #require(kernels.clipFlags.apply(extent: image.extent, arguments: [image, rows[0], rows[1], rows[2], NSNumber(value: testCase.shadow ? 1.0 : 0.0)]))
            let output = Pixels.renderFloat(flags, context: Self.rawContext, width: 1, colorSpace: nil)
            if Array(output.prefix(3)) != testCase.expected.map(Float.init) || output[3] != 1 {
                failures.append("\(testCase.name): got \(output)")
            }
        }
        #expect(failures.isEmpty, "\(failures)")
    }

    @Test("DIAG-03: Rec.2020 working values through the app's matrix match the independent oracle's flags")
    func clipMatrix() throws {
        let url = try #require(photoImagingMetallib, "run through Scripts/test-unit.sh (it builds PhotoImaging.metallib)")
        let kernels = try PhotoImagingKernels(metallibURL: url)
        let fixtures = try Self.loadFixtures()
        for (row, oracleRow) in zip(WorkingSpaces.rec2020ToLinearSRGB, fixtures.matrixRec2020ToLinearSRGB) {
            for (value, oracle) in zip(row, oracleRow) {
                #expect(abs(Double(value) - oracle) < 1e-7, "matrix constant \(value) vs oracle \(oracle)")
            }
        }
        var failures: [String] = []
        for testCase in fixtures.matrixCases {
            let image = Pixels.image(testCase.rgb.map(Float.init) + [1], width: 1, colorSpace: nil)
            let rows = WorkingSpaces.rec2020ToLinearSRGB.map { CIVector(x: CGFloat($0[0]), y: CGFloat($0[1]), z: CGFloat($0[2]), w: 0) }
            let flags = try #require(kernels.clipFlags.apply(extent: image.extent, arguments: [image, rows[0], rows[1], rows[2], NSNumber(value: testCase.shadow ? 1.0 : 0.0)]))
            let output = Pixels.renderFloat(flags, context: Self.rawContext, width: 1, colorSpace: nil)
            if Array(output.prefix(3)) != testCase.expected.map(Float.init) { failures.append("\(testCase.name): got \(output)") }

            // The app's full diagnostic branch, shown through an sRGB display transform.
            if !testCase.shadow {
                let working = Pixels.image(testCase.rgb.map(Float.init) + [1], width: 1, colorSpace: WorkingSpaces.linearRec2020)
                let map = try #require(DevelopGraph.clippingDiagnostic(working, kernels: kernels))
                let shown = Pixels.renderFloat(map, context: Self.renderContext.graphContext, width: 1, colorSpace: WorkingSpaces.sRGB)
                for channel in 0..<3 where abs(shown[channel] - Float(testCase.expected[channel])) > 2e-3 {
                    failures.append("\(testCase.name) display: got \(shown)")
                }
            }
        }
        #expect(failures.isEmpty, "\(failures)")
    }
}
