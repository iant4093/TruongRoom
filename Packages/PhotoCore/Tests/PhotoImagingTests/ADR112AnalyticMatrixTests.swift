import CoreGraphics
import CoreImage
import Foundation
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// ADR-112 amendment (item 5): 16-bit Adobe RGB (and ProPhoto, checked the same way) against a
/// double-precision oracle at the gamut edge — one channel of the output space near 0, where the
/// pure 563/256 curve has unbounded slope, so a matrix 2.8e-5 off (Core Image/ColorSync's
/// s15Fixed16 colorants) moves a code by hundreds. The oracle is S21a V162's own construction:
/// the linear Rec.2020 (D65) → output-space matrix from the published primaries and white
/// (Bradford to D50 for ProPhoto), the clamp, the embedded profile's curve inverted, rounding.
/// V162 lossless16 limits: maxAbs ≤ 64, meanAbs ≤ 8, |bias| ≤ 4 per channel.
/// `TR_ADR112_R7_FILE` adds a 1024² crop of a real R7 file (public sample) through the same band
/// path (NOT RUN without it).
@Suite("ADR-112 item 5: analytic output matrix", .serialized)
struct ADR112AnalyticMatrixTests {
    static let renderContext = try! MetalRenderContext(computeLibraryURL: photoImagingComputeMetallib)
    static let r7: URL? = ProcessInfo.processInfo.environment["TR_ADR112_R7_FILE"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
    static let chunk = 4096

    // MARK: The oracle (double precision, the verifier's formulas)

    typealias Matrix = [[Double]]
    static func multiply(_ a: Matrix, _ b: Matrix) -> Matrix {
        (0..<3).map { i in (0..<3).map { j in (0..<3).reduce(0) { $0 + a[i][$1] * b[$1][j] } } }
    }
    static func apply(_ m: Matrix, _ v: [Double]) -> [Double] { (0..<3).map { i in (0..<3).reduce(0) { $0 + m[i][$1] * v[$1] } } }
    static func inverse(_ m: Matrix) -> Matrix {
        let (a, b, c) = (m[0][0], m[0][1], m[0][2]), (d, e, f) = (m[1][0], m[1][1], m[1][2]), (g, h, i) = (m[2][0], m[2][1], m[2][2])
        let det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
        return [[(e * i - f * h) / det, (c * h - b * i) / det, (b * f - c * e) / det],
                [(f * g - d * i) / det, (a * i - c * g) / det, (c * d - a * f) / det],
                [(d * h - e * g) / det, (b * g - a * h) / det, (a * e - b * d) / det]]
    }
    static func xyz(_ xy: (Double, Double)) -> [Double] { [xy.0 / xy.1, 1, (1 - xy.0 - xy.1) / xy.1] }
    static func rgbToXYZ(_ primaries: [(Double, Double)], white: (Double, Double)) -> Matrix {
        let m: Matrix = (0..<3).map { i in primaries.map { xyz($0)[i] } }
        let scale = apply(inverse(m), xyz(white))
        return (0..<3).map { i in (0..<3).map { j in m[i][j] * scale[j] } }
    }
    static let d65 = (0.3127, 0.3290), d50 = (0.3457, 0.3585)
    static let rec2020 = [(0.708, 0.292), (0.170, 0.797), (0.131, 0.046)]
    static func oracleMatrix(_ encoding: OutputColorEncoding) -> Matrix {
        let source = rgbToXYZ(rec2020, white: d65)
        switch encoding {
        case .adobeRGB1998: return multiply(inverse(rgbToXYZ([(0.640, 0.330), (0.210, 0.710), (0.150, 0.060)], white: d65)), source)
        case .prophoto:
            let bradford: Matrix = [[0.8951, 0.2664, -0.1614], [-0.7502, 1.7135, 0.0367], [0.0389, -0.0685, 1.0296]]
            let s = apply(bradford, xyz(d65)), t = apply(bradford, xyz(d50))
            let adapt = multiply(inverse(bradford), multiply((0..<3).map { i in (0..<3).map { $0 == i ? t[i] / s[i] : 0 } }, bradford))
            return multiply(inverse(rgbToXYZ([(0.7347, 0.2653), (0.1596, 0.8404), (0.0366, 0.0001)], white: d50)), multiply(adapt, source))
        default: return [[1, 0, 0], [0, 1, 0], [0, 0, 1]]
        }
    }

    /// The inverse of the embedded profile's curve (V162's `icc_oetf`).
    static func oracleEncode(_ encoding: OutputColorEncoding) throws -> (Double) -> Double {
        let data = try #require(OutputColorSpaces.iccData(encoding))
        let icc = try #require(ADR110Rec2020ProfileTests.ICC(data))
        switch try #require(icc.curves["gTRC"]) {
        case .gamma(let g): return { pow(max($0, 0), 1 / g) }
        case .parametric(let function, let p) where function == 0:
            return { pow(max($0, 0), 1 / p[0]) }
        case .parametric(let function, let p) where function == 3:
            let (g, a, b, c, d) = (p[0], p[1], p[2], p[3], p[4])
            return { y in y < c * d ? y / c : (pow(max(y, 0), 1 / g) - b) / a }
        default:
            Issue.record("unexpected curve for \(encoding)")
            return { $0 }
        }
    }

    struct Agreement {
        var count = 0
        var maxAbs = 0
        var sumAbs = [0.0, 0.0, 0.0]
        var sum = [0.0, 0.0, 0.0]
        var worst: [Double] = []
        var meanAbs: Double { sumAbs.reduce(0, +) / Double(max(1, 3 * count)) }
        var bias: [Double] { sum.map { $0 / Double(max(1, count)) } }
    }

    /// Linear Rec.2020 pixels (RGB triples) through the real export band path into `encoding` at 16 bits, against the oracle.
    static func compare(_ pixels: [[Float]], _ encoding: OutputColorEncoding) throws -> Agreement {
        let matrix = oracleMatrix(encoding)
        let encode = try oracleEncode(encoding)
        let quantize = try #require(renderContext.quantizeRGB)
        var result = Agreement()
        var start = 0
        while start < pixels.count {
            let part = Array(pixels[start..<min(pixels.count, start + chunk)])
            let width = part.count
            var rgba = [Float](repeating: 1, count: width * 4)
            for (index, p) in part.enumerated() { rgba[index * 4] = p[0]; rgba[index * 4 + 1] = p[1]; rgba[index * 4 + 2] = p[2] }
            let band = try renderContext.makeFloatTexture(width: width, height: 1)
            let rowBytes = width * 6
            let buffer = try #require(renderContext.device.makeBuffer(length: rowBytes, options: .storageModeShared))
            try renderContext.renderExportBand(
                Pixels.image(rgba, width: width, colorSpace: WorkingSpaces.linearRec2020), imageHeight: 1, firstRow: 0, rows: 1, band: band,
                quantize: quantize, output: buffer, rowBytes: rowBytes, bitDepth: 16, colorSpace: OutputColorSpaces.renderSpace(encoding)
            )
            let codes = buffer.contents().bindMemory(to: UInt16.self, capacity: width * 3)
            for (index, p) in part.enumerated() {
                let target = apply(matrix, p.map(Double.init))
                result.count += 1
                for c in 0..<3 {
                    let expected = Int((encode(min(max(target[c], 0), 1)) * 65535).rounded())
                    let difference = Int(codes[index * 3 + c]) - expected
                    result.sum[c] += Double(difference)
                    result.sumAbs[c] += Double(abs(difference))
                    if abs(difference) > result.maxAbs {
                        result.maxAbs = abs(difference)
                        result.worst = [Double(c), Double(difference)] + target
                    }
                }
            }
            start += chunk
        }
        return result
    }

    /// Patches at the output space's gamut edge: one channel in 0 … 3e-4 (and a little below 0),
    /// the others spread over the range; converted to linear Rec.2020 with the oracle's inverse.
    static func edgePatches(_ encoding: OutputColorEncoding) -> [[Float]] {
        let toWorking = inverse(oracleMatrix(encoding))
        var state: UInt64 = 0x5452_4144_4F42_4531
        func random() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }
        let small: [Double] = [0, 1e-7, 1e-6, 3e-6, 1e-5, 2e-5, 3e-5, 5e-5, 1e-4, 3e-4, -1e-6, -3e-5]
        var patches: [[Float]] = []
        for _ in 0..<1500 {
            for edge in 0..<3 {
                var rgb = (0..<3).map { _ in 0.02 + 0.9 * random() }
                rgb[edge] = small[Int(random() * Double(small.count)) % small.count]
                let working = apply(toWorking, rgb)
                patches.append(working.map { Float($0) })
            }
        }
        return patches
    }

    @Test("Gamut-edge patches at 16 bits against the double-precision oracle within V162 lossless16 (maxAbs ≤ 64, meanAbs ≤ 8, |bias| ≤ 4): Adobe RGB and ProPhoto",
          .enabled(if: photoImagingComputeMetallib != nil))
    func gamutEdge() throws {
        var rows: [[String: Any]] = []
        for encoding in [OutputColorEncoding.adobeRGB1998, .prophoto] {
            let result = try Self.compare(Self.edgePatches(encoding), encoding)
            #expect(result.maxAbs <= 64 && result.meanAbs <= 8 && result.bias.allSatisfy { abs($0) <= 4 },
                    "\(encoding): maxAbs \(result.maxAbs) (channel, difference, target \(result.worst)), meanAbs \(result.meanAbs), bias \(result.bias)")
            rows.append(["encoding": encoding.rawValue, "patches": result.count, "maxAbs": result.maxAbs, "meanAbs": result.meanAbs,
                         "bias": result.bias, "worst": result.worst])
        }
        writeS21aEvidence("ADR112-gamut-edge.json", ["rows": rows, "limits": ["maxAbs": 64, "meanAbs": 8, "bias": 4]])
    }

    @Test("A real R7 crop (1024², float32 provider render) at 16 bits against the oracle within V162 lossless16: Adobe RGB and ProPhoto",
          .enabled(if: r7 != nil && photoImagingComputeMetallib != nil))
    func realR7() throws {
        let url = try #require(Self.r7)
        let provider = CIRAWFilterProvider(renderContext: Self.renderContext)
        let handle = try S04OrientationAndRealPhotoTests.handle(url)
        let (config, _) = S04OrientationAndRealPhotoTests.config(handle, provider.inspect(handle))
        let full = try provider.fullResolutionImage(handle, config: config)
        let side = 1024
        let rect = CGRect(x: (full.extent.width - CGFloat(side)) / 2, y: (full.extent.height - CGFloat(side)) / 2, width: CGFloat(side), height: CGFloat(side))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: side, height: side, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        descriptor.storageMode = .shared
        let texture = try #require(Self.renderContext.device.makeTexture(descriptor: descriptor))
        let cropped = full.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
        try Self.renderContext.renderProviderFloat(cropped, into: texture, context: Self.renderContext.makeEphemeralProviderContext(precision: .fullFloat))
        var floats = [Float](repeating: 0, count: side * side * 4)
        floats.withUnsafeMutableBytes { texture.getBytes($0.baseAddress!, bytesPerRow: side * 16, from: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0) }
        let pixels = (0..<(side * side)).map { [floats[$0 * 4], floats[$0 * 4 + 1], floats[$0 * 4 + 2]] }
        var rows: [[String: Any]] = []
        for encoding in [OutputColorEncoding.adobeRGB1998, .prophoto] {
            let result = try Self.compare(pixels, encoding)
            #expect(result.maxAbs <= 64 && result.meanAbs <= 8 && result.bias.allSatisfy { abs($0) <= 4 },
                    "\(encoding): maxAbs \(result.maxAbs) (\(result.worst)), meanAbs \(result.meanAbs), bias \(result.bias)")
            rows.append(["encoding": encoding.rawValue, "pixels": result.count, "maxAbs": result.maxAbs, "meanAbs": result.meanAbs, "bias": result.bias,
                         "worst": result.worst])
        }
        writeS21aEvidence("ADR112-real-r7.json", ["file": url.lastPathComponent, "rows": rows])
    }
}
