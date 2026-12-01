import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Metal
import Testing
import PhotoContracts
import PhotoDomain
import PhotoParsers
@testable import PhotoImaging

/// S21a color and real-photo tests (S21 brief 6.1 and 6.3):
///
/// - **I21-2** a synthetic 512² Rec.2020 patch chart goes through the real export band path
///   (`exportGraphContext` into the output space, our quantizer) and every encoder at its highest
///   fidelity, into every format × depth × space; the file is reopened with ImageIO, converted by
///   Core Graphics **from the file's own tag** to linear Rec.2020, and every patch must be within
///   ΔE00 ≤ 1.0 of its analytic value. A deliberately mis-tagged control must fail the same bar.
///   ADR-116 (user decision 2026-11-02; disclosed post-result change, made after I21-2's 8-bit P3 JPEG 1.04 and AVIF 1.85):
///   for 8-bit lossy outputs (JPEG, HEIC, AVIF, lossy JPEG XL at 8 bits) the gates are (A) per patch ΔE00 ≤ 1.0 between the
///   app's file and an independent reference encode of the oracle's exact 8-bit codes, written by the verifier with the same
///   codec, quality, subsampling and profile, both decoded by the verifier's independent decoders, and (B) the chart's mean
///   ΔE00 against the oracle ≤ 1.0; per-patch ΔE00 against the oracle is kept as a report-only column. ADR-115 review D-7
///   and ADR-116 item 4 (2026-11-03): gates A and B are judged **outside this target** by
///   `Tests/IndependentVerifier/adr116_gate_a.py` in ``adr116GatesByVerifier()``: the verifier computes the oracle's exact
///   8-bit codes analytically (`--emit-codes`), this test writes the reference chart of exactly those codes with the
///   **same encoder implementation the app uses** (ImageIO), called here directly with the app's settings (never the
///   app's export code), and the verifier decodes both files with its own independent decoders (Pillow, pillow-heif;
///   ADR-114 chroma) and judges them, with the +3-code control it must fail. The ColorSync/ImageIO comparison made in
///   ``colorTagFixture()`` is a report-only "in-target cross-check" and gates nothing. Every other output keeps per patch
///   ≤ 1.0 against the oracle, judged here.
/// - **I21-1** (real R7 files; explicit corpus only, HEAVY): every format at its default depth and
///   space reopens at the oriented size with the right depth, tag and orientation.
/// - **M21-3 probes** (light, measured not asserted): which profile name ImageIO reports per format
///   and space; whether its TIFF writer honors LZW and Deflate at 8 and 16 bits; what a failed AVIF
///   Finalize leaves next to a URL destination (the reason the app never uses one).
/// - **M21-1, M21-2, I21-5** (HEAVY; `TR_S21A_MEASURE=1`, the corpus, one at a time under the heavy
///   lease): every encoder × depth at 6960×4640 on 5 R7 frames; JPEG XL effort × threads; a
///   16,000×3,800 frame per format.
@Suite("S21a color tags (I21-2), real photos (I21-1), probes and measurements (M21)", .serialized)
struct S21aColorAndRealPhotoTests {
    static let renderContext = try! MetalRenderContext(computeLibraryURL: photoImagingComputeMetallib)
    static let measure = ProcessInfo.processInfo.environment["TR_S21A_MEASURE"] == "1" && corpusFolder != nil
    static let chartSide = 512
    static let stripe = 32
    static let adr116Verifier = "Tests/IndependentVerifier/adr116_gate_a.py (ADR-116 gates A and B; ADR-115 review D-7)"
    static let crossCheckLabel = "in-target cross-check (ImageIO/ColorSync; not ADR-116 gate A)"
    /// ADR-115 D-7: the pinned S21a venv's python3 (`TR_S21A_VENV_PYTHON`, e.g. `<data root>/TestWork/S21a/venv/bin/python3`).
    /// With it, ``adr116GatesByVerifier()`` runs `adr116_gate_a.py` on fresh charts and the control in this suite (gated
    /// marker `ADR116-gate-A`); without it the ADR-116 gate is NOT RUN (Scripts/test-unit.sh reports the missing marker).
    static let venvPython: String? = ProcessInfo.processInfo.environment["TR_S21A_VENV_PYTHON"].flatMap { $0.isEmpty ? nil : $0 }
    static let adr116Script = repositoryRoot.appending(path: "Tests/IndependentVerifier/adr116_gate_a.py").path(percentEncoded: false)

    /// A failure of the in-target ImageIO decode or reference encode (thrown, never recorded as an expectation here, so the
    /// report-only cross-check cannot fail a test; a gating caller fails by the thrown error).
    struct ImageIOStepError: Error, CustomStringConvertible {
        let description: String
    }

    /// 16 patches as linear sRGB (inside every output gamut, so no space clips them).
    static let patches: [[Double]] = [
        [0.02, 0.02, 0.02], [0.18, 0.18, 0.18], [0.5, 0.5, 0.5], [0.9, 0.9, 0.9],
        [0.6, 0.05, 0.05], [0.05, 0.6, 0.05], [0.05, 0.05, 0.6], [0.6, 0.6, 0.05],
        [0.05, 0.6, 0.6], [0.6, 0.05, 0.6], [0.45, 0.28, 0.2], [0.2, 0.35, 0.6],
        [0.15, 0.3, 0.1], [1.0, 0.02, 0.02], [0.02, 1.0, 0.02], [0.02, 0.02, 1.0],
    ]
    /// Linear BT.709/sRGB → linear BT.2020 (ITU-R BT.2087).
    static let srgbToRec2020: [[Double]] = [
        [0.627404, 0.329283, 0.043313], [0.069097, 0.919540, 0.011362], [0.016391, 0.088013, 0.895595],
    ]
    /// Linear BT.2020 → CIE XYZ (D65).
    static let rec2020ToXYZ: [[Double]] = [
        [0.636958, 0.144617, 0.168881], [0.262700, 0.677998, 0.059302], [0.000000, 0.028073, 1.060985],
    ]

    static func rec2020(_ patch: [Double]) -> [Double] {
        srgbToRec2020.map { row in row[0] * patch[0] + row[1] * patch[1] + row[2] * patch[2] }
    }

    /// The chart: vertical stripes (every row is the same, so row order cannot matter), linear Rec.2020.
    static func chartImage() -> CIImage {
        var rgba = [Float](repeating: 1, count: chartSide * chartSide * 4)
        for y in 0..<chartSide {
            for x in 0..<chartSide {
                let value = rec2020(patches[x / stripe])
                let offset = (y * chartSide + x) * 4
                rgba[offset] = Float(value[0])
                rgba[offset + 1] = Float(value[1])
                rgba[offset + 2] = Float(value[2])
            }
        }
        return Pixels.image(rgba, width: chartSide, colorSpace: WorkingSpaces.linearRec2020)
    }

    /// The chart through the export band path (one 512-row band) into `encoding`, quantized by our kernel.
    static func chartRaster(_ encoding: OutputColorEncoding, bits: Int) throws -> OutputRaster {
        let quantize = try #require(renderContext.quantizeRGB)
        let band = try renderContext.makeFloatTexture(width: chartSide, height: chartSide)
        let rowBytes = chartSide * 3 * (bits / 8)
        let buffer = try #require(renderContext.device.makeBuffer(length: rowBytes * chartSide, options: .storageModeShared))
        try renderContext.renderExportBand(
            chartImage(), imageHeight: chartSide, firstRow: 0, rows: chartSide, band: band, quantize: quantize, output: buffer,
            rowBytes: rowBytes, bitDepth: bits, colorSpace: OutputColorSpaces.renderSpace(encoding)
        )
        return OutputRaster(width: chartSide, height: chartSide, bitsPerSample: bits, rowBytes: rowBytes,
                            bytes: UnsafeMutableRawBufferPointer(start: buffer.contents(), count: rowBytes * chartSide), owner: buffer,
                            colorEncoding: encoding)
    }

    /// Reopens an encoded chart with ImageIO and converts it, by the file's own tag, to linear
    /// Rec.2020; returns the mean of the central 8×8 pixels of each stripe. Throws ``ImageIOStepError`` (no expectation is
    /// recorded here): a gating caller fails by the error, the report-only cross-check records it.
    static func decodedPatches(_ data: Data) throws -> [[Double]] {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ImageIOStepError(description: "ImageIO cannot open the encoded chart")
        }
        guard image.width == chartSide && image.height == chartSide else {
            throw ImageIOStepError(description: "the encoded chart is \(image.width)×\(image.height), not \(chartSide)×\(chartSide)")
        }
        var pixels = [Float](repeating: 0, count: chartSide * chartSide * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { raw in
            guard let context = CGContext(
                data: raw.baseAddress, width: chartSide, height: chartSide, bitsPerComponent: 32, bytesPerRow: chartSide * 16,
                space: WorkingSpaces.linearRec2020,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) else { return false }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: chartSide, height: chartSide))
            return true
        }
        guard drawn else { throw ImageIOStepError(description: "Core Graphics could not draw the chart into linear Rec.2020") }
        return (0..<patches.count).map { index in
            var sum = [0.0, 0.0, 0.0]
            for y in (chartSide / 2 - 4)..<(chartSide / 2 + 4) {
                for x in (index * stripe + stripe / 2 - 4)..<(index * stripe + stripe / 2 + 4) {
                    for channel in 0..<3 { sum[channel] += Double(pixels[(y * chartSide + x) * 4 + channel]) }
                }
            }
            return sum.map { $0 / 64 }
        }
    }

    static func lab(_ rec2020: [Double]) -> (Double, Double, Double) {
        let xyz = rec2020ToXYZ.map { row in row[0] * rec2020[0] + row[1] * rec2020[1] + row[2] * rec2020[2] }
        func f(_ t: Double) -> Double { t > 216.0 / 24389.0 ? cbrt(t) : (24389.0 / 27.0 * t + 16) / 116 }
        let fx = f(xyz[0] / 0.95047), fy = f(xyz[1]), fz = f(xyz[2] / 1.08883)
        return (116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz))
    }

    /// CIEDE2000 (Sharma, Wu, Dalal 2005).
    static func deltaE00(_ one: (Double, Double, Double), _ two: (Double, Double, Double)) -> Double {
        let (l1, a1, b1) = one, (l2, a2, b2) = two
        let c1 = (a1 * a1 + b1 * b1).squareRoot(), c2 = (a2 * a2 + b2 * b2).squareRoot(), cBar = (c1 + c2) / 2
        let g = 0.5 * (1 - (pow(cBar, 7) / (pow(cBar, 7) + pow(25.0, 7))).squareRoot())
        let a1p = (1 + g) * a1, a2p = (1 + g) * a2
        let c1p = (a1p * a1p + b1 * b1).squareRoot(), c2p = (a2p * a2p + b2 * b2).squareRoot()
        func hue(_ b: Double, _ a: Double) -> Double {
            if a == 0 && b == 0 { return 0 }
            let h = atan2(b, a) * 180 / .pi
            return h < 0 ? h + 360 : h
        }
        let h1 = hue(b1, a1p), h2 = hue(b2, a2p)
        var dh = 0.0
        if c1p * c2p != 0 {
            dh = h2 - h1
            if dh > 180 { dh -= 360 } else if dh < -180 { dh += 360 }
        }
        let dH = 2 * (c1p * c2p).squareRoot() * sin(dh * .pi / 360)
        let lBar = (l1 + l2) / 2, cBarP = (c1p + c2p) / 2
        var hBar = h1 + h2
        if c1p * c2p != 0 {
            if abs(h1 - h2) > 180 { hBar = (h1 + h2 < 360) ? (h1 + h2 + 360) / 2 : (h1 + h2 - 360) / 2 } else { hBar = (h1 + h2) / 2 }
        }
        let t = 1 - 0.17 * cos((hBar - 30) * .pi / 180) + 0.24 * cos(2 * hBar * .pi / 180) + 0.32 * cos((3 * hBar + 6) * .pi / 180)
            - 0.20 * cos((4 * hBar - 63) * .pi / 180)
        let rc = 2 * (pow(cBarP, 7) / (pow(cBarP, 7) + pow(25.0, 7))).squareRoot()
        let sl = 1 + 0.015 * pow(lBar - 50, 2) / (20 + pow(lBar - 50, 2)).squareRoot()
        let sc = 1 + 0.045 * cBarP, sh = 1 + 0.015 * cBarP * t
        let rt = -sin(2 * 30 * exp(-pow((hBar - 275) / 25, 2)) * .pi / 180) * rc
        let dl = (l2 - l1) / sl, dc = (c2p - c1p) / sc, dhTerm = dH / sh
        return (dl * dl + dc * dc + dhTerm * dhTerm + rt * dc * dhTerm).squareRoot()
    }

    /// ΔE00 of every decoded patch against its analytic value.
    static func patchErrors(_ data: Data) throws -> [Double] {
        let decoded = try decodedPatches(data)
        return zip(patches, decoded).map { deltaE00(lab(rec2020($0)), lab($1)) }
    }

    /// ADR-116: an 8-bit lossy output (JPEG, HEIC, AVIF, lossy JPEG XL at 8 bits).
    static func isEightBitLossy(_ settings: ExportSettings) -> Bool {
        settings.bitDepth == 8 && !settings.format.isAlwaysLossless && !(settings.format.offersLosslessChoice && settings.lossless)
    }

    /// Report-only in-target cross-check (not ADR-116 gate A; ADR-115 D-7): the chart's codes as ColorSync converts the
    /// analytic linear Rec.2020 patches into the app file's own embedded profile, rounded half to even, written by ImageIO
    /// as `typeIdentifier` at `quality` with that same profile. ColorSync and ImageIO are Apple's, as are the app's, so this
    /// cannot see an error they share; gate A is `adr116_gate_a.py`'s. Throws ``ImageIOStepError``; records no expectation.
    static func referenceEncode(like appFile: Data, typeIdentifier: String, quality: Double) throws -> Data {
        guard let appSource = CGImageSourceCreateWithData(appFile as CFData, nil),
              let appImage = CGImageSourceCreateImageAtIndex(appSource, 0, nil) else {
            throw ImageIOStepError(description: "ImageIO cannot open the app's file")
        }
        guard let space = appImage.colorSpace else { throw ImageIOStepError(description: "the app's file carries no profile") }
        var linear = [Float](repeating: 1, count: chartSide * chartSide * 4)
        for y in 0..<chartSide {
            for x in 0..<chartSide {
                let value = rec2020(patches[x / stripe])
                for channel in 0..<3 { linear[(y * chartSide + x) * 4 + channel] = Float(value[channel]) }
            }
        }
        let floatInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let linearProvider = CGDataProvider(data: linear.withUnsafeBytes { Data($0) } as CFData),
              let linearImage = CGImage(
                  width: chartSide, height: chartSide, bitsPerComponent: 32, bitsPerPixel: 128, bytesPerRow: chartSide * 16,
                  space: WorkingSpaces.linearRec2020, bitmapInfo: CGBitmapInfo(rawValue: floatInfo),
                  provider: linearProvider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw ImageIOStepError(description: "the linear Rec.2020 oracle image could not be made")
        }
        var converted = [Float](repeating: 0, count: chartSide * chartSide * 4)
        let drawn: Bool = converted.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: chartSide, height: chartSide, bitsPerComponent: 32,
                                          bytesPerRow: chartSide * 16, space: space, bitmapInfo: floatInfo) else { return false }
            context.interpolationQuality = .none
            context.draw(linearImage, in: CGRect(x: 0, y: 0, width: chartSide, height: chartSide))
            return true
        }
        guard drawn else { throw ImageIOStepError(description: "ColorSync could not convert the oracle into the file's profile") }
        var codes = [UInt8](repeating: 0, count: chartSide * chartSide * 3)
        for pixel in 0..<(chartSide * chartSide) {
            for channel in 0..<3 {
                let value = Double(min(max(converted[pixel * 4 + channel], 0), 1)) * 255
                codes[pixel * 3 + channel] = UInt8(value.rounded(.toNearestOrEven))
            }
        }
        guard let codeProvider = CGDataProvider(data: Data(codes) as CFData),
              let image = CGImage(
                  width: chartSide, height: chartSide, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: chartSide * 3, space: space,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: codeProvider,
                  decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw ImageIOStepError(description: "the 8-bit code image could not be made")
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, typeIdentifier as CFString, 1, nil) else {
            throw ImageIOStepError(description: "ImageIO has no \(typeIdentifier) destination")
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality, kCGImagePropertyOrientation: 1,
                                        kCGImageDestinationEmbedThumbnail: false]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ImageIOStepError(description: "ImageIO could not finalize the \(typeIdentifier) cross-check file") }
        return output as Data
    }

    /// The ImageIO type and the encoded quality of an 8-bit lossy ImageIO output (the settings' own mapping, ADR-038).
    static func referenceType(_ settings: ExportSettings) -> (String, Double)? {
        let quality = settings.imageIOQuality ?? 0.9
        switch settings.format {
        case .jpeg: return ("public.jpeg", quality)
        case .heic: return ("public.heic", quality)
        case .avif: return ("public.avif", ImageIOAVIFEncoder.encodedQuality(settings))
        default: return nil
        }
    }

    /// Highest-fidelity settings of a format at a depth and space (lossless where the format has it).
    static func fidelitySettings(_ format: ExportFormat, depth: Int, space: ExportColorSpace) -> ExportSettings {
        var settings = ExportSettings(format: format).with(bitDepth: depth).with(colorSpace: space)
        if format.offersLosslessChoice { settings = settings.with(lossless: true) }
        if settings.qualityPercent != nil { settings = settings.with(qualityPercent: 100) }
        return settings
    }

    /// ADR-116 / ADR-115 D-7: writes an 8-bit lossy chart file exactly as the app's encoder produced it, and its sidecar,
    /// into `folder` for `adr116_gate_a.py`, which judges gates A and B. Returns the file name.
    @discardableResult
    static func writeADR116Chart(_ data: Data, name: String, settings: ExportSettings, imageIOType: String, quality: Double,
                                 role: String, into folder: URL) throws -> String {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = "\(name).\(settings.format.fileExtension)"
        try data.write(to: folder.appending(path: file))
        let chart: [String: Any] = ["side": chartSide, "stripe": stripe, "linearSRGBPatches": patches, "srgbToRec2020": srgbToRec2020]
        let sidecar: [String: Any] = [
            "schema": "adr116-chart/1", "file": file, "role": role, "format": settings.format.rawValue, "bitDepth": settings.bitDepth,
            "colorSpace": settings.colorSpace.rawValue, "encoding": settings.colorEncoding.rawValue, "imageIOType": imageIOType,
            "imageIOQuality": quality, "qualityPercent": settings.qualityPercent ?? -1, "chart": chart, "judgedBy": adr116Verifier,
        ]
        let json = try JSONSerialization.data(withJSONObject: sidecar, options: [.prettyPrinted, .sortedKeys])
        try json.write(to: folder.appending(path: "\(name).json"))
        return file
    }

    /// ADR-116 item 4: the reference chart of the oracle's exact codes (16 stripes, as `adr116_gate_a.py --emit-codes`
    /// computed them), written by the **app's encoder implementation**, ImageIO, called here with the app's settings:
    /// the same type and lossy quality, the same colour space tag (`OutputColorSpaces.cgColorSpace` of the encoding),
    /// orientation 1, no thumbnail. The app's JPEG writer inserts the space's ICC when ImageIO wrote none (sRGB); the
    /// reference gets the app file's own ICC segments the same way. Never the app's export code.
    static func imageIOReference(codes: [[Int]], settings: ExportSettings, typeIdentifier: String, quality: Double,
                                 like appFile: Data) throws -> Data {
        guard codes.count == patches.count, codes.allSatisfy({ $0.count == 3 && $0.allSatisfy { (0...255).contains($0) } }) else {
            throw ImageIOStepError(description: "the emitted codes are not 16 RGB triples of 0…255: \(codes)")
        }
        var bytes = [UInt8](repeating: 0, count: chartSide * chartSide * 3)
        for y in 0..<chartSide {
            for x in 0..<chartSide {
                for channel in 0..<3 { bytes[(y * chartSide + x) * 3 + channel] = UInt8(codes[x / stripe][channel]) }
            }
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(
                  width: chartSide, height: chartSide, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: chartSide * 3,
                  space: OutputColorSpaces.cgColorSpace(settings.colorEncoding), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw ImageIOStepError(description: "the reference code image could not be made")
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, typeIdentifier as CFString, 1, nil) else {
            throw ImageIOStepError(description: "ImageIO has no \(typeIdentifier) destination")
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality, kCGImagePropertyOrientation: 1,
                                        kCGImageDestinationEmbedThumbnail: false]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw ImageIOStepError(description: "ImageIO could not finalize the \(typeIdentifier) reference")
        }
        var reference = output as Data
        if typeIdentifier == "public.jpeg", jpegICCSegments(reference).isEmpty {
            reference = insertJPEGSegments(jpegICCSegments(appFile), into: reference)
        }
        return reference
    }

    /// The APP2 `ICC_PROFILE` segments of a JPEG stream (marker, length and payload), in order.
    static func jpegICCSegments(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        var found: [Data] = []
        var index = 2
        while index + 4 <= bytes.count, bytes[index] == 0xFF, bytes[index + 1] != 0xDA, bytes[index + 1] != 0xD9 {
            let length = Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
            guard length >= 2, index + 2 + length <= bytes.count else { break }
            if bytes[index + 1] == 0xE2, length >= 14, Array(bytes[(index + 4)..<(index + 16)]) == Array("ICC_PROFILE".utf8) + [0] {
                found.append(Data(bytes[index..<(index + 2 + length)]))
            }
            index += 2 + length
        }
        return found
    }

    /// `segments` inserted after the SOI and the leading APP0/APP1 segments of a JPEG stream.
    static func insertJPEGSegments(_ segments: [Data], into data: Data) -> Data {
        guard !segments.isEmpty else { return data }
        let bytes = [UInt8](data)
        var index = 2
        while index + 4 <= bytes.count, bytes[index] == 0xFF, bytes[index + 1] == 0xE0 || bytes[index + 1] == 0xE1 {
            index += 2 + (Int(bytes[index + 2]) << 8 | Int(bytes[index + 3]))
        }
        var result = Data(bytes[0..<index])
        for segment in segments { result.append(segment) }
        result.append(Data(bytes[index...]))
        return result
    }

    /// The report-only in-target cross-check of one 8-bit lossy file (never an expectation; errors are recorded, not thrown).
    static func inTargetCrossCheck(_ appFile: Data, typeIdentifier: String, quality: Double) -> [String: Any] {
        do {
            let reference = try referenceEncode(like: appFile, typeIdentifier: typeIdentifier, quality: quality)
            let perPatch = zip(try decodedPatches(appFile), try decodedPatches(reference)).map { deltaE00(lab($0), lab($1)) }
            return ["label": crossCheckLabel, "maxDeltaE00VsImageIOReference": perPatch.max() ?? 0, "perPatch": perPatch,
                    "referenceBytes": reference.count, "referenceQuality": quality]
        } catch {
            return ["label": crossCheckLabel, "error": "\(error)"]
        }
    }

    @Test("ΔE00 reference values (Sharma et al.) hold for the test's own implementation")
    func deltaEReference() {
        #expect(abs(Self.deltaE00((50, 2.6772, -79.7751), (50, 0, -82.7485)) - 2.0425) < 1e-3)
        #expect(abs(Self.deltaE00((50, 2.5, 0), (73, 25, -18)) - 27.1492) < 1e-3)
        #expect(abs(Self.deltaE00((2.0776, 0.0795, -1.1350), (0.9033, -0.0636, -0.5514)) - 0.9082) < 1e-3)
        #expect(Self.deltaE00((50, 10, 10), (50, 10, 10)) == 0)
    }

    @Test("I21-2: the Rec.2020 patch chart through the real band path into every format × depth × space reopens within ΔE00 ≤ 1.0 per patch by the file's own tag (8-bit lossy: the ADR-116 gates)",
          .enabled(if: photoImagingComputeMetallib != nil))
    func colorTagFixture() throws {
        let registry = EncoderRegistry()
        var rows: [[String: Any]] = []
        var worst = 0.0, worstCrossCheck = 0.0
        for format in registry.formats {
            for depth in format.bitDepths {
                for space in format.colorSpaces(bitDepth: depth) {
                    let settings = Self.fidelitySettings(format, depth: depth, space: space)
                    let raster = try Self.chartRaster(settings.colorEncoding, bits: settings.rasterBitDepth)
                    let sink = MemorySink()
                    _ = try registry.encoder(for: format).encode(raster, metadata: .requiredOnly(software: "I21-2"), settings: settings,
                                                                 sink: .consumer(sink), isCancelled: { false })
                    let errors = try Self.patchErrors(sink.data)
                    let maximum = errors.max() ?? .infinity
                    let mean = errors.reduce(0, +) / Double(errors.count)
                    let label = "\(format) \(depth)-bit \(space)"
                    var row: [String: Any] = ["format": format.rawValue, "bitDepth": depth, "colorSpace": space.rawValue,
                                              "encoding": settings.colorEncoding.rawValue, "bytes": sink.data.count, "maxDeltaE00": maximum,
                                              "meanDeltaE00": mean, "perPatchDeltaE00": errors, "quality": settings.qualityPercent ?? -1,
                                              "lossless": settings.lossless]
                    if Self.isEightBitLossy(settings) {
                        // ADR-116 gates A and B are judged by adr116_gate_a.py on the file written here (ADR-115 D-7), not in
                        // this target: nothing below is an expectation. The ImageIO/ColorSync values are report-only.
                        let (type, quality) = try #require(Self.referenceType(settings), "\(label): an ImageIO 8-bit lossy format")
                        let crossCheck = Self.inTargetCrossCheck(sink.data, typeIdentifier: type, quality: quality)
                        worstCrossCheck = max(worstCrossCheck, crossCheck["maxDeltaE00VsImageIOReference"] as? Double ?? 0)
                        row["gate"] = "ADR-116 (8-bit lossy): gates A and B judged by \(Self.adr116Verifier), not here"
                        row["imageIOQuality"] = quality
                        row["reportOnly_inTargetCrossCheck"] = crossCheck
                        row["reportOnly_inTargetMeanDeltaE00VsOracle"] = mean
                        row["reportOnly_maxDeltaE00VsOracle"] = maximum
                    } else {
                        worst = max(worst, maximum)
                        #expect(maximum <= 1.0, "\(label): ΔE00 per patch \(errors.map { String(format: "%.2f", $0) })")
                        row["gate"] = "per patch ≤ 1.0 against the oracle"
                    }
                    rows.append(row)
                }
            }
        }
        let jxlCombinations: Int = LibJXLEncoder.isLinked ? 9 : 0
        let offered: Int = 4 + 9 + 9 + 8 + 8 + jxlCombinations
        #expect(rows.count == offered, "every offered combination was checked: \(rows.count)")
        writeS21aEvidence("I21-2-color-tags.json", [
            "rows": rows, "tolerance": ["maxDeltaE00PerPatch": 1.0, "adr116GateAMaxDeltaE00VsReference": 1.0, "adr116GateBMeanDeltaE00VsOracle": 1.0],
            "worst": worst, "reportOnly_worstInTargetCrossCheck": worstCrossCheck, "jxlIncluded": LibJXLEncoder.isLinked,
            "scoringChange": "ADR-116 (user 2026-11-02; disclosed post-result change after 8-bit P3 JPEG 1.04 / AVIF 1.85): 8-bit lossy outputs "
                + "are gated against an independent reference encode of the oracle's exact codes (A) and by the chart mean against the oracle (B)",
            "adr116Gates": "judged by \(Self.adr116Verifier) in adr116GatesByVerifier (analytic oracle codes; reference written with "
                + "ImageIO, the app's encoder, and the app's settings; the verifier's own decoders; literal ICC reading; ADR-116 item 4); "
                + "this file's ADR-116 rows gate nothing here; the verifier's report is I21-2-adr116-verification.json",
            "inTargetCrossCheck": "\(Self.crossCheckLabel): ColorSync's codes in the file's profile, written and decoded by ImageIO; report-only",
            "decoder": "ImageIO, converted by Core Graphics from the file's own tag to linear Rec.2020 (judges the non-ADR-116 rows only)",
        ])
    }

    @Test("I21-2 control: Display P3 pixels deliberately tagged sRGB fail the same ΔE00 bar (the check can tell a mis-tag)",
          .enabled(if: photoImagingComputeMetallib != nil))
    func misTaggedControlFails() throws {
        let p3 = try Self.chartRaster(.displayP3, bits: 16)
        // The same bytes, claimed to be sRGB.
        let lying = OutputRaster(width: p3.width, height: p3.height, bitsPerSample: 16, rowBytes: p3.rowBytes, bytes: p3.bytes, owner: p3,
                                 colorEncoding: .srgb)
        let sink = MemorySink()
        _ = try ImageIOTIFFEncoder().encode(lying, metadata: .requiredOnly(software: "control"), settings: .tiff16Default, sink: .consumer(sink),
                                            isCancelled: { false })
        let errors = try Self.patchErrors(sink.data)
        #expect((errors.max() ?? 0) > 1.0, "the mis-tagged control must fail: \(errors.map { String(format: "%.2f", $0) })")
        #expect(errors[1] < 1.0, "a neutral patch is the same in both spaces; the saturated ones give it away")
        writeS21aEvidence("I21-2-control.json", ["maxDeltaE00": errors.max() ?? 0, "perPatch": errors])
    }

    /// The +3-code control: the app's own 8-bit P3 JPEG raster of the chart with every code moved by +3 (clamped), what a
    /// wrong curve or matrix of one step would write, encoded by the app's JPEG encoder.
    static func plusThreeControl() throws -> (data: Data, settings: ExportSettings) {
        let settings = fidelitySettings(.jpeg, depth: 8, space: .displayP3)
        let raster = try chartRaster(settings.colorEncoding, bits: 8)
        let shifted = UnsafeMutableRawBufferPointer.allocate(byteCount: raster.byteCount, alignment: 16)
        defer { shifted.deallocate() }
        for index in 0..<raster.byteCount { shifted[index] = UInt8(min(255, Int(raster.bytes[index]) + 3)) }
        let wrong = OutputRaster(width: raster.width, height: raster.height, bitsPerSample: 8, rowBytes: raster.rowBytes, bytes: shifted,
                                 owner: raster, colorEncoding: raster.colorEncoding)
        let sink = MemorySink()
        _ = try EncoderRegistry().encoder(for: .jpeg).encode(wrong, metadata: .requiredOnly(software: "control"), settings: settings,
                                                             sink: .consumer(sink), isCancelled: { false })
        return (sink.data, settings)
    }

    @Test("I21-2 ADR-116 gates A and B judged by the verifier (ADR-115 D-7): every 8-bit lossy chart and the +3 control through adr116_gate_a.py in the pinned venv; the run must PASS (the control must fail gate A)",
          .enabled(if: photoImagingComputeMetallib != nil && venvPython != nil))
    func adr116GatesByVerifier() throws {
        let python = try #require(Self.venvPython)
        let folder = FileManager.default.temporaryDirectory.appending(path: "adr116-gate-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let registry = EncoderRegistry()
        var products = 0
        var written: [(String, Data, ExportSettings, String, Double)] = []
        for format in registry.formats {
            for depth in format.bitDepths {
                for space in format.colorSpaces(bitDepth: depth) {
                    let settings = Self.fidelitySettings(format, depth: depth, space: space)
                    guard Self.isEightBitLossy(settings) else { continue }
                    let raster = try Self.chartRaster(settings.colorEncoding, bits: settings.rasterBitDepth)
                    let sink = MemorySink()
                    _ = try registry.encoder(for: format).encode(raster, metadata: .requiredOnly(software: "I21-2"), settings: settings,
                                                                 sink: .consumer(sink), isCancelled: { false })
                    let (type, quality) = try #require(Self.referenceType(settings), "\(format) \(depth)-bit \(space): an ImageIO 8-bit lossy format")
                    let name = "\(format.rawValue)-\(depth)-\(space.rawValue)"
                    try Self.writeADR116Chart(sink.data, name: name, settings: settings, imageIOType: type, quality: quality, role: "product",
                                              into: folder)
                    written.append((name, sink.data, settings, type, quality))
                    products += 1
                }
            }
        }
        #expect(products > 0, "the 8-bit lossy combinations were written")
        let control = try Self.plusThreeControl()
        let (type, quality) = try #require(Self.referenceType(control.settings))
        try Self.writeADR116Chart(control.data, name: "control-jpeg-8-displayP3-plus3", settings: control.settings, imageIOType: type,
                                  quality: quality, role: "control-plus3", into: folder)
        written.append(("control-jpeg-8-displayP3-plus3", control.data, control.settings, type, quality))
        // 1. The verifier computes the oracle's exact codes from each app file's own tag.
        let emitted = try S09Oracle.run(python, ["-I", Self.adr116Script, "--emit-codes", "--charts", folder.path(percentEncoded: false)])
        try #require(emitted.status == 0, "adr116_gate_a.py --emit-codes exit \(emitted.status): \(String(decoding: emitted.stdout, as: UTF8.self).suffix(400)) \(emitted.stderr.suffix(400))")
        // 2. The reference of exactly those codes, written by ImageIO (the app's encoder) with the app's settings.
        for (name, appFile, settings, typeIdentifier, imageIOQuality) in written {
            let codesJSON = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appending(path: "\(name).codes.json")))
            let codes = try #require((codesJSON as? [String: Any])?["codes"] as? [[Int]], "\(name): emitted codes")
            let reference = try Self.imageIOReference(codes: codes, settings: settings, typeIdentifier: typeIdentifier, quality: imageIOQuality,
                                                      like: appFile)
            let referenceFile = "\(name)-reference.\(settings.format.fileExtension)"
            try reference.write(to: folder.appending(path: referenceFile))
            let sidecarURL = folder.appending(path: "\(name).json")
            var sidecar = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: sidecarURL)) as? [String: Any])
            sidecar["reference"] = ["file": referenceFile, "encoder": "ImageIO \(typeIdentifier) (the app's encoder implementation, called by the test; ADR-116 item 4)",
                                    "imageIOQuality": imageIOQuality, "codes": codes] as [String: Any]
            try JSONSerialization.data(withJSONObject: sidecar, options: [.prettyPrinted, .sortedKeys]).write(to: sidecarURL)
        }
        // 3. Both files decoded by the verifier's independent decoders; gates A and B.
        let result = try S09Oracle.run(python, ["-I", Self.adr116Script, "--charts", folder.path(percentEncoded: false)])
        let verification = folder.appending(path: "verification-adr116.json")
        if let s21aEvidence, let data = try? Data(contentsOf: verification) {
            try? FileManager.default.createDirectory(at: s21aEvidence, withIntermediateDirectories: true)
            try? data.write(to: s21aEvidence.appending(path: "I21-2-adr116-verification.json"))
        }
        recordGatedRun("ADR116-gate-A")
        // 0 PASS; 1 FAIL; 3 NOT RUN (a row could not be judged): only a PASS passes.
        #expect(result.status == 0, "adr116_gate_a.py exit \(result.status): \(String(decoding: result.stdout, as: UTF8.self).suffix(600)) \(result.stderr.suffix(400))")
    }

    @Test("I21-2 ADR-116 control (report-only here): the +3-code P3 JPEG is encoded; adr116GatesByVerifier has the verifier fail it on gate A",
          .enabled(if: photoImagingComputeMetallib != nil))
    func referenceGateControlFails() throws {
        let (data, settings) = try Self.plusThreeControl()
        #expect(!data.isEmpty, "the control JPEG was encoded")
        let (type, quality) = try #require(Self.referenceType(settings))
        // ADR-115 D-7 / ADR-116 item 4: the verifier judges the control in adr116GatesByVerifier; here it is report-only.
        writeS21aEvidence("I21-2-adr116-control.json", [
            "judgedBy": "\(Self.adr116Verifier), in adr116GatesByVerifier",
            "reportOnly_inTargetCrossCheck": Self.inTargetCrossCheck(data, typeIdentifier: type, quality: quality),
        ])
    }

    // MARK: M21-3 probes (light; measured, not asserted beyond what must hold)

    @Test("M21-3 probe: the profile name ImageIO reports for every ImageIO format × space (the tags V160 then checks from the profile itself)")
    func profileNameProbe() throws {
        var names: [String: String] = [:]
        for format in S21aSupport.imageIOFormats {
            for depth in format.bitDepths {
                for space in format.colorSpaces(bitDepth: depth) {
                    let settings = ExportSettings(format: format).with(bitDepth: depth).with(colorSpace: space)
                    let (data, _) = try S21aSupport.encode(settings)
                    let name = try S21aSupport.properties(data)[kCGImagePropertyProfileName] as? String
                    names["\(format.rawValue)/\(depth)/\(space.rawValue)"] = name ?? "none"
                }
            }
        }
        #expect(names.count == 4 + 9 + 9 + 8 + 8)
        #expect(names["avif/8/displayP3"] == "Display P3", "ADR-038: AVIF's default space is ICC-tagged")
        writeS21aEvidence("M21-3-profile-names.json", names)
    }

    @Test("M21-3 probe: does ImageIO's TIFF writer honor LZW (5) and Deflate (8) at 8 and 16 bits? (recorded; they stay refused until judged)")
    func tiffCompressionProbe() throws {
        var rows: [[String: Any]] = []
        for depth in [8, 16] {
            let raster = try S21aSupport.raster(bits: depth, width: 512, height: 512)
            let image = try ImageIOEncoding.makeImage(raster)
            for (name, tag) in [("none", 1), ("lzw", 5), ("deflate", 8)] {
                let sink = MemorySink()
                let properties: [CFString: Any] = [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: tag]]
                let written = (try? withExtendedLifetime(raster) {
                    try ImageIOEncoding.write(image, typeIdentifier: "public.tiff", properties: properties, sink: .consumer(sink))
                }) != nil
                let ifd = OutputStructure.tiffIFD0(sink.data)
                let reopened = CGImageSourceCreateWithData(sink.data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
                rows.append(["depth": depth, "asked": name, "askedTag": tag, "written": written, "compressionTag": Int(ifd[259]?.value ?? 0),
                             "bytes": sink.data.count, "reopens": reopened != nil, "reopenedBits": reopened?.bitsPerComponent ?? 0,
                             "honored": Int(ifd[259]?.value ?? 0) == tag])
            }
        }
        #expect(rows.first { $0["asked"] as? String == "none" && $0["depth"] as? Int == 16 }?["honored"] as? Bool == true, "uncompressed is honored")
        writeS21aEvidence("M21-3-tiff-compression.json", ["rows": rows, "decision": "LZW/Deflate are offered only if honored at both depths (C21-14)"])
    }

    @Test("M21-3 probe: a failed AVIF Finalize (quality 1.0) with a URL destination, and what it leaves in the folder — why the app encodes in memory")
    func failedFinalizeProbe() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "s21a-finalize-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let raster = try S21aSupport.raster(bits: 8, encoding: .displayP3)
        let image = try ImageIOEncoding.makeImage(raster)
        let url = folder.appending(path: "probe.avif")
        var finalized = false
        if let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.avif" as CFString, 1, nil) {
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 1.0] as CFDictionary)
            finalized = withExtendedLifetime(raster) { CGImageDestinationFinalize(destination) }
        }
        let left = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        let sizes = left.map { name in
            ((try? FileManager.default.attributesOfItem(atPath: folder.appending(path: name).path(percentEncoded: false)))?[.size] as? Int) ?? -1
        }
        // The same request through the app's encoder: capped at 0.99, in memory, succeeds, and leaves nothing anywhere.
        let top = ExportSettings(format: .avif, bitDepth: 8, colorSpace: .displayP3, qualityPercent: 100, lossless: false, effort: nil, tiffCompression: nil)
        let sink = MemorySink()
        _ = try ImageIOAVIFEncoder().encode(raster, metadata: .requiredOnly(software: "t"), settings: top, sink: .consumer(sink), isCancelled: { false })
        #expect(!sink.data.isEmpty)
        writeS21aEvidence("M21-3-failed-finalize.json", [
            "finalizedAtQuality1": finalized, "entriesLeft": left.count, "hiddenEntries": left.filter { $0.hasPrefix(".") }.count, "sizes": sizes,
            "appEncoderBytesAtQuality100": sink.data.count,
            "note": "names are not recorded; Q17 saw Finalize fail and leave a 0-byte hidden temporary",
        ])
    }

    // MARK: I21-1 real photos (HEAVY; explicit corpus only)

    static func export(_ engine: DevelopRenderEngine, _ url: URL, settings: ExportSettings, encoder: any ImageEncoder)
        async throws -> (data: Data, width: Int, height: Int, encodeMilliseconds: Int, lifetimeMax: Int) {
        let handle = try S04OrientationAndRealPhotoTests.handle(url)
        let inspection = try await engine.inspectForExport(handle)
        let recipe = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: try ExposureValue(hundredths: 30))
        return try await engine.withExportLease { lease in
            let outcome = try lease.render(ExportRenderRequest(source: handle, inspection: inspection, recipe: recipe,
                                                               bitDepth: settings.rasterBitDepth, colorEncoding: settings.colorEncoding)) { _ in }
            let sink = MemorySink()
            let metadata = OutputMetadataBuilder().read(sourceAt: url, settings: settings.metadata, software: "I21-1")
            let facts = try encoder.encode(outcome.raster, metadata: metadata, settings: settings, sink: .consumer(sink), isCancelled: { false })
            return (sink.data, outcome.raster.width, outcome.raster.height, facts.milliseconds, lease.lifetimeMaximumFootprint)
        }
    }

    @Test("I21-1: three real R7 files (RAW, C-RAW, a portrait) in every format at its default depth and space reopen at the oriented size with the right depth, tag and orientation",
          .enabled(if: corpusFolder != nil && photoImagingMetallib != nil))
    func i21RealExports() async throws {
        let engine = try S06MeasurementTests.engine()
        defer { engine.shutdown() }
        let user = S04OrientationAndRealPhotoTests.corpusFiles(["user"]).filter { $0.pathExtension.uppercased() == "CR3" }
        let r7 = S04OrientationAndRealPhotoTests.corpusFiles(["r7"])
        let portrait = (user + r7).first { url in (try? S04OrientationAndRealPhotoTests.handle(url).orientation.swapsAxes) == true }
        let files = Array(([user.first, r7.first, portrait] as [URL?]).compactMap { $0 }.prefix(3))
        #expect(files.count >= 2, "R7 files are needed")
        let registry = EncoderRegistry()
        var rows: [[String: Any]] = []
        for (index, url) in files.enumerated() {
            let handle = try S04OrientationAndRealPhotoTests.handle(url)
            let oriented = handle.orientation.orientedSize(width: handle.declaredWidth, height: handle.declaredHeight)
            for format in registry.formats {
                let settings = ExportSettings(format: format)
                let result = try await Self.export(engine, url, settings: settings, encoder: try registry.encoder(for: format))
                let inspection = try S21aSupport.inspect(result.data, format)
                let failed = inspection.failedCheck(expectedWidth: oriented.width, expectedHeight: oriented.height, settings: settings)
                #expect(failed == nil, "file \(index) \(format): \(failed ?? "")")
                #expect(result.width == oriented.width && result.height == oriented.height)
                rows.append(["file": index, "portrait": handle.orientation.swapsAxes, "format": format.rawValue, "bitDepth": settings.bitDepth,
                             "colorSpace": settings.colorSpace.rawValue, "width": inspection.width, "height": inspection.height,
                             "bytes": result.data.count, "encodeMs": result.encodeMilliseconds, "streamBitDepth": inspection.effectiveBitDepth,
                             "containerColor": inspection.containerColor ?? "n/a", "failed": failed ?? "none"])
            }
        }
        writeS21aEvidence("I21-1-real-exports.json", ["rows": rows, "jxlIncluded": LibJXLEncoder.isLinked])
        #expect(rows.count == files.count * registry.formats.count)
    }

    // MARK: M21-1, M21-2, I21-5 (HEAVY)

    @Test("M21-1: every encoder × depth at full size on 5 R7 frames — encode time, lifetime-max footprint, bytes (seeds the EstimateBook)",
          .enabled(if: measure))
    func m21EncodersAtFullSize() async throws {
        let engine = try S06MeasurementTests.engine()
        defer { engine.shutdown() }
        let registry = EncoderRegistry()
        let frames = S04OrientationAndRealPhotoTests.corpusFiles(["r7", "user"]).filter {
            (try? S04OrientationAndRealPhotoTests.handle($0).cameraModel) == "Canon EOS R7"
        }.prefix(5)
        var rows: [[String: Any]] = []
        for (index, url) in frames.enumerated() {
            for format in registry.formats {
                var variants = format.bitDepths.map { ExportSettings(format: format).with(bitDepth: $0) }
                if format.offersLosslessChoice { variants += format.bitDepths.map { ExportSettings(format: format).with(bitDepth: $0).with(lossless: true) } }
                for settings in variants {
                    let baseline = MetalRenderContext.physicalFootprint()
                    let started = MetalRenderContext.now()
                    let (result, peak) = try await Self.sampledAsync {
                        try await Self.export(engine, url, settings: settings, encoder: try registry.encoder(for: format))
                    }
                    let pixels = result.width * result.height
                    rows.append([
                        "frame": index, "format": format.rawValue, "bitDepth": settings.bitDepth, "lossless": settings.lossless,
                        "colorSpace": settings.colorSpace.rawValue, "megapixels": Double(pixels) / 1e6, "encodeMs": result.encodeMilliseconds,
                        "wallSeconds": MetalRenderContext.now() - started, "outputBytes": result.data.count,
                        "bytesPerPixel": Double(result.data.count) / Double(max(1, pixels)), "baselineFootprint": baseline,
                        "sampledPeakFootprint": peak, "lifetimeMax": result.lifetimeMax,
                        "estimateBytes": Int(ExportItemDescriptor.outputEstimateBytes(width: result.width, height: result.height, settings: settings)),
                    ])
                    // Batch B1-D: an export render is judged by the export budget (ADR-079, 5 GiB while the
                    // item holds the heavy lane), as S06's own measurements are since its phase 2.
                    #expect(result.lifetimeMax <= ExportLimits.exportMemoryBudgetBytes,
                            "A8: \(format) \(settings.bitDepth)-bit stayed within the 5 GiB export budget (ADR-079)")
                }
            }
        }
        writeS21aEvidence("M21-1-encoders.json", [
            "rows": rows, "budgetBytes": ExportLimits.exportMemoryBudgetBytes, "q17": "AVIF 1.3–1.7 s, +0.11–0.34 GiB; JXL effort 7 2.3–2.6 s, +0.5 GiB; lossless 16-bit 13.5 s",
            "sampler": "in-process 4 Hz phys_footprint + kernel lifetime max; note: the output is held in a memory sink here",
        ])
        #expect(!rows.isEmpty)
    }

    @Test("M21-2: JPEG XL effort 1/3/5/7 × worker threads 2/4/default at full size — time and footprint", .enabled(if: measure && LibJXLEncoder.isLinked))
    func m21JXLEffortAndThreads() async throws {
        let engine = try S06MeasurementTests.engine()
        defer { engine.shutdown() }
        let url = try #require(S04OrientationAndRealPhotoTests.corpusFiles(["r7"]).first)
        var rows: [[String: Any]] = []
        for effort in [1, 3, 5, 7] {
            for threads in [2, 4, 0] {
                let settings = ExportSettings(format: .jxl).with(effort: effort)
                let baseline = MetalRenderContext.physicalFootprint()
                let (result, peak) = try await Self.sampledAsync {
                    try await Self.export(engine, url, settings: settings, encoder: LibJXLEncoder(workerThreads: threads))
                }
                rows.append(["effort": effort, "threads": threads == 0 ? "libjxl default" : "\(threads)", "encodeMs": result.encodeMilliseconds,
                             "bytes": result.data.count, "baselineFootprint": baseline, "sampledPeakFootprint": peak, "lifetimeMax": result.lifetimeMax])
            }
        }
        writeS21aEvidence("M21-2-jxl-effort-threads.json", ["rows": rows, "cap": ExportSettings.maximumJXLEffort,
                                                            "appThreads": LibJXLEncoder.workerThreads,
                                                            "note": "slider latency while encoding is RU-10's measurement"])
        #expect(rows.count == 12)
    }

    @Test("I21-5: a 16,000 × 3,800 synthetic frame per format encodes and reopens (or the format's refusal is recorded)", .enabled(if: measure))
    func i21WideFrame() throws {
        let registry = EncoderRegistry()
        var rows: [[String: Any]] = []
        for format in registry.formats {
            let settings = ExportSettings(format: format)
            let raster = try Self.wideRaster(bits: settings.rasterBitDepth, encoding: settings.colorEncoding)
            let sink = CountingAndKeepingSink()
            do {
                let facts = try registry.encoder(for: format).encode(raster, metadata: .requiredOnly(software: "I21-5"), settings: settings,
                                                                     sink: .consumer(sink), isCancelled: { false })
                let inspection = try S21aSupport.inspect(sink.data, format)
                let failed = inspection.failedCheck(expectedWidth: 16_000, expectedHeight: 3_800, settings: settings)
                rows.append(["format": format.rawValue, "encoded": true, "bytes": sink.data.count, "encodeMs": facts.milliseconds,
                             "failedCheck": failed ?? "none"])
                #expect(failed == nil, "\(format): \(failed ?? "")")
            } catch {
                rows.append(["format": format.rawValue, "encoded": false, "error": "\(error)".prefix(200).description])
                Issue.record("\(format) refused 16,000 × 3,800: preflight must say so (\(error))")
            }
        }
        writeS21aEvidence("I21-5-wide-frame.json", ["rows": rows])
    }

    /// A 16,000 × 3,800 raster: one textured row written per 16 rows and copied (a per-pixel Swift
    /// loop over 60.8 MP would dominate the test in a debug build).
    static func wideRaster(bits: Int, encoding: OutputColorEncoding) throws -> OutputRaster {
        let width = 16_000, height = 3_800
        let raster = try OutputRaster.allocate(width: width, height: height, bitsPerSample: bits, colorEncoding: encoding)
        let base = try #require(raster.bytes.baseAddress)
        let step = bits / 8
        for y in stride(from: 0, to: height, by: 16) {
            let row = base + y * raster.rowBytes
            var state = UInt32(truncatingIfNeeded: 0x9E37_79B9 &+ UInt32(y))
            for sample in 0..<(width * 3) {
                state = state &* 1_664_525 &+ 1_013_904_223
                // A horizontal ramp plus a little noise, so lossy coders see texture.
                let ramp = UInt32(sample / 3) * 200 / UInt32(width) + 20
                let value = UInt8(truncatingIfNeeded: ramp + (state >> 29))
                row.storeBytes(of: value, toByteOffset: sample * step + (step - 1), as: UInt8.self)
                if step == 2 { row.storeBytes(of: UInt8(truncatingIfNeeded: state >> 16), toByteOffset: sample * step, as: UInt8.self) }
            }
            for copy in 1..<min(16, height - y) { (row + copy * raster.rowBytes).copyMemory(from: row, byteCount: width * 3 * step) }
        }
        return raster
    }

    /// Samples the physical footprint at 4 Hz while an async body runs.
    static func sampledAsync<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> (T, Int) {
        let peak = FootprintPeak()
        let sampler = Task.detached {
            while !Task.isCancelled {
                peak.record(MetalRenderContext.physicalFootprint())
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        defer { sampler.cancel() }
        let result = try await body()
        peak.record(MetalRenderContext.physicalFootprint())
        return (result, peak.value)
    }
}

/// The largest footprint a sampler saw.
final class FootprintPeak: @unchecked Sendable {
    private let lock = NSLock()
    private var maximum = 0
    func record(_ value: Int) { lock.withLock { maximum = max(maximum, value) } }
    var value: Int { lock.withLock { maximum } }
}

/// A sink that keeps the bytes (I21-5 reopens them).
final class CountingAndKeepingSink: OutputByteSink, @unchecked Sendable {
    private(set) var data = Data()
    var firstError: PhotoError? { nil }
    var bytesWritten: Int64 { Int64(data.count) }
    func write(_ bytes: UnsafeRawBufferPointer) -> Bool {
        data.append(contentsOf: bytes)
        return true
    }
}
