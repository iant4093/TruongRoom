import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// ADR-112: Adobe RGB exports carry the exact 563/256 curve of the standard Adobe RGB (1998)
/// profile they are tagged with (Core Image alone encodes gamma 2.2). A linear grey ramp goes
/// through the real export band path (linear Adobe RGB render, our quantizer's 563/256 encode) and
/// the real encoders; the raster's encoded gamma fits 563/256 within 1e-4, every 8-bit code is the
/// exact 563/256 code, and each file decodes back to the ramp by its embedded profile read
/// literally (ADR110Rec2020ProfileTests.ICC) and by ImageIO. ProPhoto (gamma 1.8 with its toe) is
/// held to its own profile across the same ramp as a regression guard.
@Suite("ADR-112 Adobe RGB 563/256", .serialized)
struct ADR112AdobeRGBTests {
    static let renderContext = try! MetalRenderContext(computeLibraryURL: photoImagingComputeMetallib)
    static let width = 1024
    static let rows = 4
    static let exact = 563.0 / 256.0

    /// Linear ramp values of the columns: 0 … 1.
    static func value(_ x: Int) -> Double { Double(x) / Double(width - 1) }

    static func rampImage() -> CIImage {
        var rgba = [Float](repeating: 1, count: width * rows * 4)
        for y in 0..<rows {
            for x in 0..<width {
                for c in 0..<3 { rgba[(y * width + x) * 4 + c] = Float(value(x)) }
            }
        }
        return Pixels.image(rgba, width: width, colorSpace: WorkingSpaces.linearRec2020)
    }

    static func rampRaster(_ encoding: OutputColorEncoding, bits: Int) throws -> OutputRaster {
        let quantize = try #require(renderContext.quantizeRGB)
        let band = try renderContext.makeFloatTexture(width: width, height: rows)
        let rowBytes = width * 3 * (bits / 8)
        let buffer = try #require(renderContext.device.makeBuffer(length: rowBytes * rows, options: .storageModeShared))
        try renderContext.renderExportBand(
            rampImage(), imageHeight: rows, firstRow: 0, rows: rows, band: band, quantize: quantize, output: buffer,
            rowBytes: rowBytes, bitDepth: bits, colorSpace: OutputColorSpaces.renderSpace(encoding)
        )
        return OutputRaster(width: width, height: rows, bitsPerSample: bits, rowBytes: rowBytes,
                            bytes: UnsafeMutableRawBufferPointer(start: buffer.contents(), count: rowBytes * rows), owner: buffer,
                            colorEncoding: encoding)
    }

    /// Green-channel codes of row 1, normalized.
    static func codes(_ raster: OutputRaster) -> [Double] {
        (0..<width).map { x in
            let offset = raster.rowBytes + x * 3 * (raster.bitsPerSample / 8) + raster.bitsPerSample / 8
            if raster.bitsPerSample == 8 { return Double(raster.bytes[offset]) / 255 }
            return Double(UInt16(raster.bytes[offset]) | UInt16(raster.bytes[offset + 1]) << 8) / 65535
        }
    }

    /// Least-squares decoding gamma of encoded `codes` over the ramp (v > 0.05): log v = γ log e.
    static func fittedGamma(_ codes: [Double]) -> Double {
        var numerator = 0.0, denominator = 0.0
        for x in 0..<width where value(x) > 0.05 && codes[x] > 0 {
            numerator += log(value(x)) * log(codes[x])
            denominator += log(codes[x]) * log(codes[x])
        }
        return numerator / denominator
    }

    /// The file's green-channel codes of row 1 (no conversion: a 16-bit context of the image's
    /// own space) and its embedded profile; and ImageIO's decode to linear Rec.2020.
    static func decode(_ data: Data) throws -> (codes: [Double], icc: Data?, imageIO: [Double]) {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let space = try #require(image.colorSpace)
        var raw = [UInt16](repeating: 0, count: width * rows * 4)
        raw.withUnsafeMutableBytes { bytes in
            let context = CGContext(data: bytes.baseAddress, width: width, height: rows, bitsPerComponent: 16, bytesPerRow: width * 8, space: space,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
            context?.interpolationQuality = .none
            context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: rows))
        }
        var linear = [Float](repeating: 0, count: width * rows * 4)
        linear.withUnsafeMutableBytes { bytes in
            let context = CGContext(data: bytes.baseAddress, width: width, height: rows, bitsPerComponent: 32, bytesPerRow: width * 16,
                                    space: WorkingSpaces.linearRec2020,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            context?.interpolationQuality = .none
            context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: rows))
        }
        // Row 1 counted from the top; CGContext memory is top row first.
        let row = 1
        let codes = (0..<width).map { Double(raw[(row * width + $0) * 4 + 1]) / 65535 }
        let decoded = (0..<width).map { Double(linear[(row * width + $0) * 4 + 1]) }
        return (codes, space.copyICCData() as Data?, decoded)
    }

    static func settings(_ format: ExportFormat, depth: Int, space: ExportColorSpace) -> ExportSettings {
        ADR110Rec2020ProfileTests.settings(format, depth: depth, space: space)
    }

    @Test("Adobe RGB and ProPhoto render as unclamped linear Rec.2020 and are encoded by our quantizer (analytic matrix, exact curve); the tags stay the standard profiles; provenance names the curve")
    func mapping() {
        #expect(OutputColorSpaces.cgColorSpace(.adobeRGB1998).name == CGColorSpace.adobeRGB1998)
        #expect(OutputColorSpaces.cgColorSpace(.prophoto) === ProPhotoGamma18Profile.colorSpace, "ADR-113")
        for encoding in [OutputColorEncoding.adobeRGB1998, .prophoto] {
            let band = OutputColorSpaces.renderSpace(encoding)
            #expect(band.colorSpace === WorkingSpaces.linearRec2020 && !band.clamped && band.encode != nil, "\(encoding): the working space, unclamped")
        }
        if case .gamma(let g) = OutputColorSpaces.renderSpace(.adobeRGB1998).encode?.curve { #expect(g == 563.0 / 256.0) } else { Issue.record("Adobe RGB curve") }
        for encoding in OutputColorEncoding.allCases where ![.adobeRGB1998, .prophoto].contains(encoding) {
            let band = OutputColorSpaces.renderSpace(encoding)
            #expect(band.encode == nil && band.clamped, "\(encoding) is encoded by Core Image")
        }
        #expect(OutputColorEncoding.adobeRGB1998.transferCurve == "gamma 563/256 (2.19921875)")
    }

    @Test("The export raster of a linear ramp: encoded gamma 563/256 within 1e-4 (16-bit), every 8-bit code the exact 563/256 code, ProPhoto inverse of its own curve",
          .enabled(if: photoImagingComputeMetallib != nil))
    func rasterCurve() throws {
        let sixteen = Self.codes(try Self.rampRaster(.adobeRGB1998, bits: 16))
        let gamma = Self.fittedGamma(sixteen)
        #expect(abs(gamma - Self.exact) <= 1e-4, "fitted gamma \(gamma)")
        let worst16 = (0..<Self.width).map { abs(sixteen[$0] * 65535 - (pow(Self.value($0), 1 / Self.exact) * 65535).rounded()) }.max() ?? 99
        #expect(worst16 <= 1, "16-bit codes within one of the exact 563/256 code: \(worst16)")
        let eight = Self.codes(try Self.rampRaster(.adobeRGB1998, bits: 8))
        let off = (0..<Self.width).filter { (eight[$0] * 255).rounded() != (pow(Self.value($0), 1 / Self.exact) * 255).rounded() }
        #expect(off.isEmpty, "8-bit codes not the exact 563/256 code at ramp positions \(off.prefix(10))")
        // ProPhoto (ADR-113): the quantizer's encoding is the inverse of the profile's curve (pure gamma 1.8, no toe).
        let prophoto = Self.codes(try Self.rampRaster(.prophoto, bits: 16))
        let prophotoData = try #require(OutputColorSpaces.iccData(.prophoto))
        let icc = try #require(ADR110Rec2020ProfileTests.ICC(prophotoData))
        let worstProPhoto = (0..<Self.width).map { abs((icc.decode("gTRC", prophoto[$0]) ?? 9) - Self.value($0)) }.max() ?? 9
        #expect(worstProPhoto <= 4e-5, "ProPhoto decode(encode(v)) - v up to \(worstProPhoto)")
        writeS21aEvidence("ADR112-raster-curve.json", ["fittedGamma": gamma, "worst16BitCodes": worst16, "eightBitCodesOff": off.count,
                                                      "prophotoWorst": worstProPhoto])
    }

    @Test("Every format × depth offering Adobe RGB (and ProPhoto): the ramp decodes back by the embedded profile read literally and by ImageIO; the tag is the standard profile",
          .enabled(if: photoImagingComputeMetallib != nil))
    func roundTrips() throws {
        let registry = EncoderRegistry()
        var rows: [[String: Any]] = []
        for format in registry.formats {
            for depth in format.bitDepths {
                for space in format.colorSpaces(bitDepth: depth) where [ExportColorSpace.adobeRGB1998, .prophoto].contains(space) {
                    let settings = Self.settings(format, depth: depth, space: space)
                    let raster = try Self.rampRaster(settings.colorEncoding, bits: settings.rasterBitDepth)
                    let sink = MemorySink()
                    _ = try registry.encoder(for: format).encode(raster, metadata: .requiredOnly(software: "ADR-112"), settings: settings,
                                                                 sink: .consumer(sink), isCancelled: { false })
                    let label = "\(format.rawValue) \(depth)-bit \(space.rawValue)"
                    let decoded = try Self.decode(sink.data)
                    let icc = try #require(decoded.icc.flatMap { ADR110Rec2020ProfileTests.ICC($0) }, "\(label) carries a profile")
                    if space == .adobeRGB1998 {
                        #expect(icc.description == "Adobe RGB (1998)" && icc.curves["gTRC"] == .gamma(563.0 / 256.0), "\(label): \(icc.description)")
                    }
                    let lossy = settings.lossless != true && [ExportFormat.jpeg, .heic, .avif, .jxl].contains(format)
                    // Lossless: within half a code of the output depth through the curve's slope; lossy coders of a smooth ramp a few codes.
                    let codeStep = depth == 8 ? 1.0 / 255 : (depth == 10 ? 1.0 / 1023 : 1.0 / 65535)
                    var worstLiteral = 0.0, worstImageIO = 0.0
                    var worstAt: [Double] = []
                    for x in 0..<Self.width where Self.value(x) > 0.02 {
                        let v = Self.value(x)
                        // d linear / d encoded value, at the encoded value e = v^(256/563).
                        let slope = Self.exact * pow(pow(v, 1 / Self.exact), Self.exact - 1)
                        // Lossless 8-bit: half a code; 16-bit: one code (the kernel's float32 pow); lossy (incl. ImageIO's 16 → 10-bit reduction): four codes.
                        let codes = lossy ? 4.0 : (depth == 8 ? 0.51 : 1.01)
                        let allowance = codes * codeStep * slope + 1e-6
                        let literal = (icc.decode("gTRC", decoded.codes[x]) ?? 9) - v
                        if abs(literal) / allowance > worstLiteral {
                            worstLiteral = abs(literal) / allowance
                            worstAt = [Double(x), v, decoded.codes[x], Self.codes(raster)[x], literal]
                        }
                        // ImageIO: ColorSync reads the Adobe RGB (1998) profile as gamma 2.2 (ADR-112: ≤ 0.27 % in linear light).
                        let imageIO = decoded.imageIO[x] - v
                        worstImageIO = max(worstImageIO, abs(imageIO) / (allowance + 0.003 * v))
                    }
                    #expect(worstLiteral <= 1, "\(label): literal profile decode off by \(worstLiteral) allowances")
                    #expect(worstImageIO <= 1, "\(label): ImageIO decode off by \(worstImageIO) allowances")
                    rows.append(["format": format.rawValue, "bitDepth": depth, "colorSpace": space.rawValue, "worstLiteral": worstLiteral,
                                 "worstImageIO": worstImageIO, "profile": icc.description, "worstAt": worstAt])
                }
            }
        }
        #expect(rows.contains { ($0["colorSpace"] as? String) == "adobeRGB1998" })
        writeS21aEvidence("ADR112-round-trips.json", ["rows": rows])
    }
}
