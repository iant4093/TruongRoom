import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// ADR-110 (S21a V162): Rec.2020 exports in the ICC formats are tagged with TruongRoom's Rec.2020
/// (gamma 2.4) profile, which states the curve Core Image's `itur_2020` encoding carries. Checked
/// per format, depth and color space through the real export band path and the real encoders: a
/// linear 0.18 grey patch is written as the expected code and decoded back to 0.18 both by a
/// literal ICC decoder (this file's own: the embedded profile's curves applied as written, as
/// Adobe's engine and lcms do) and by ImageIO with Core Graphics (macOS's ColorSync).
@Suite("ADR-110 Rec.2020 gamma 2.4 profile", .serialized)
struct ADR110Rec2020ProfileTests {
    static let renderContext = try! MetalRenderContext(computeLibraryURL: photoImagingComputeMetallib)
    static let side = 64
    static let grey = 0.18

    // MARK: A literal ICC decoder (matrix/TRC display profiles)

    struct ICC {
        enum Curve: Equatable {
            case gamma(Double)
            case table([Double])
            case parametric(function: Int, parameters: [Double])
        }

        let description: String
        let profileClass: String
        let version: UInt8
        let colorants: [String: [Double]]
        let curves: [String: Curve]
        let tags: [String]

        init?(_ data: Data) {
            let bytes = [UInt8](data)
            guard bytes.count >= 132, String(bytes: bytes[36..<40], encoding: .ascii) == "acsp" else { return nil }
            func be32(_ offset: Int) -> UInt32 {
                UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16 | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
            }
            func be16(_ offset: Int) -> Int { Int(bytes[offset]) << 8 | Int(bytes[offset + 1]) }
            func s15(_ offset: Int) -> Double { Double(Int32(bitPattern: be32(offset))) / 65536 }
            version = bytes[8]
            profileClass = String(bytes: bytes[12..<16], encoding: .ascii) ?? "?"
            var colorants: [String: [Double]] = [:]
            var curves: [String: Curve] = [:]
            var tags: [String] = []
            var description = ""
            for index in 0..<Int(be32(128)) {
                let entry = 132 + index * 12
                guard entry + 12 <= bytes.count else { return nil }
                let signature = String(bytes: bytes[entry..<entry + 4], encoding: .ascii) ?? "?"
                let offset = Int(be32(entry + 4)), length = Int(be32(entry + 8))
                guard offset + length <= bytes.count, length >= 8 else { return nil }
                tags.append(signature)
                let type = String(bytes: bytes[offset..<offset + 4], encoding: .ascii) ?? "?"
                switch (signature, type) {
                case (_, "XYZ ") where ["rXYZ", "gXYZ", "bXYZ", "wtpt"].contains(signature):
                    colorants[signature] = [s15(offset + 8), s15(offset + 12), s15(offset + 16)]
                case (_, "para"):
                    let function = be16(offset + 8)
                    let count = [1, 3, 4, 5, 7][min(function, 4)]
                    curves[signature] = .parametric(function: function, parameters: (0..<count).map { s15(offset + 12 + $0 * 4) })
                case (_, "curv"):
                    let count = Int(be32(offset + 8))
                    if count == 1 {
                        curves[signature] = .gamma(Double(be16(offset + 12)) / 256)
                    } else {
                        curves[signature] = .table((0..<count).map { Double(be16(offset + 12 + $0 * 2)) / 65535 })
                    }
                case ("desc", "mluc"):
                    let stringLength = Int(be32(offset + 20)), stringOffset = Int(be32(offset + 24))
                    let start = offset + stringOffset
                    var units: [UInt16] = []
                    for position in stride(from: start, to: min(start + stringLength, bytes.count) - 1, by: 2) {
                        units.append(UInt16(bytes[position]) << 8 | UInt16(bytes[position + 1]))
                    }
                    description = String(decoding: units, as: UTF16.self)
                case ("desc", "desc"):
                    let count = Int(be32(offset + 8))
                    description = String(decoding: bytes[(offset + 12)..<min(offset + 12 + count, bytes.count)].prefix { $0 != 0 }, as: UTF8.self)
                default: break
                }
            }
            self.description = description
            self.colorants = colorants
            self.curves = curves
            self.tags = tags
        }

        /// The channel's EOTF exactly as the profile writes it (ICC.1 10.18 parametric functions).
        func decode(_ channel: String, _ value: Double) -> Double? {
            guard let curve = curves[channel], value.isFinite else { return nil }
            switch curve {
            case .gamma(let g): return pow(value, g)
            case .table(let table):
                let position = value * Double(table.count - 1)
                let low = Int(position.rounded(.down)), high = min(low + 1, table.count - 1)
                return table[low] + (table[high] - table[low]) * (position - Double(low))
            case .parametric(let function, let p):
                switch function {
                case 0: return pow(value, p[0])
                case 1: return value >= -p[2] / p[1] ? pow(p[1] * value + p[2], p[0]) : 0
                case 2: return value >= -p[2] / p[1] ? pow(p[1] * value + p[2], p[0]) + p[3] : p[3]
                case 3: return value >= p[4] ? pow(p[1] * value + p[2], p[0]) : p[3] * value
                case 4: return value >= p[4] ? pow(p[1] * value + p[2], p[0]) + p[5] : p[3] * value + p[6]
                default: return nil
                }
            }
        }
    }

    // MARK: The patch through the real export band path

    static func patchImage() -> CIImage {
        let rgba = [Float](repeating: 0, count: side * side * 4).enumerated().map { $0.offset % 4 == 3 ? 1 : Float(grey) }
        return Pixels.image(rgba, width: side, colorSpace: WorkingSpaces.linearRec2020)
    }

    static func patchRaster(_ encoding: OutputColorEncoding, bits: Int) throws -> OutputRaster {
        let quantize = try #require(renderContext.quantizeRGB)
        let band = try renderContext.makeFloatTexture(width: side, height: side)
        let rowBytes = side * 3 * (bits / 8)
        let buffer = try #require(renderContext.device.makeBuffer(length: rowBytes * side, options: .storageModeShared))
        try renderContext.renderExportBand(
            patchImage(), imageHeight: side, firstRow: 0, rows: side, band: band, quantize: quantize, output: buffer,
            rowBytes: rowBytes, bitDepth: bits, colorSpace: OutputColorSpaces.renderSpace(encoding)
        )
        return OutputRaster(width: side, height: side, bitsPerSample: bits, rowBytes: rowBytes,
                            bytes: UnsafeMutableRawBufferPointer(start: buffer.contents(), count: rowBytes * side), owner: buffer,
                            colorEncoding: encoding)
    }

    /// The raster's centre code of each channel, normalized.
    static func rasterCode(_ raster: OutputRaster) -> [Double] {
        let offset = (side / 2) * raster.rowBytes + (side / 2) * 3 * (raster.bitsPerSample / 8)
        return (0..<3).map { channel in
            if raster.bitsPerSample == 8 { return Double(raster.bytes[offset + channel]) / 255 }
            let at = offset + channel * 2
            return Double(UInt16(raster.bytes[at]) | UInt16(raster.bytes[at + 1]) << 8) / 65535
        }
    }

    /// What the file's decoder hands out before any color conversion: the centre pixel's channel
    /// codes, normalized (drawn into a float context of the image's own space, which converts
    /// nothing), and the image's embedded profile.
    static func fileCodes(_ data: Data) throws -> (codes: [Double], icc: Data?, bits: Int) {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let space = try #require(image.colorSpace)
        var pixels = [UInt16](repeating: 0, count: side * side * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { raw in
            guard let context = CGContext(
                data: raw.baseAddress, width: side, height: side, bitsPerComponent: 16, bytesPerRow: side * 8, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
            ) else { return false }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        #expect(drawn, "a 16-bit context of the image's own space")
        let centre = ((side / 2) * side + side / 2) * 4
        let embedded = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])?[kCGImagePropertyProfileName] != nil
        return ((0..<3).map { Double(pixels[centre + $0]) / 65535 }, embedded ? space.copyICCData() as Data? : nil, image.bitsPerComponent)
    }

    /// ImageIO + Core Graphics: the file converted by its own tag to linear Rec.2020, centre pixel.
    static func imageIODecode(_ data: Data) throws -> [Double] {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var pixels = [Float](repeating: 0, count: side * side * 4)
        pixels.withUnsafeMutableBytes { raw in
            let context = CGContext(
                data: raw.baseAddress, width: side, height: side, bitsPerComponent: 32, bytesPerRow: side * 16, space: WorkingSpaces.linearRec2020,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            )
            context?.interpolationQuality = .none
            context?.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        let centre = ((side / 2) * side + side / 2) * 4
        return (0..<3).map { Double(pixels[centre + $0]) }
    }

    /// The `colr` boxes of an ISOBMFF file (HEIC, AVIF): "prof"/"rICC" or "nclx p/t/m".
    static func colrBoxes(_ data: Data) -> [String] {
        let bytes = [UInt8](data)
        var found: [String] = []
        var index = 0
        while index + 18 < bytes.count {
            if bytes[index + 4] == 0x63, bytes[index + 5] == 0x6F, bytes[index + 6] == 0x6C, bytes[index + 7] == 0x72 {
                let kind = String(bytes: bytes[(index + 8)..<(index + 12)], encoding: .ascii) ?? "?"
                if kind == "nclx" {
                    let p = Int(bytes[index + 12]) << 8 | Int(bytes[index + 13]), t = Int(bytes[index + 14]) << 8 | Int(bytes[index + 15])
                    let m = Int(bytes[index + 16]) << 8 | Int(bytes[index + 17])
                    found.append("nclx \(p)/\(t)/\(m)")
                } else if kind == "prof" || kind == "rICC" {
                    found.append(kind)
                }
            }
            index += 1
        }
        return found
    }

    /// Highest-fidelity settings of a format at a depth and space (lossless where offered).
    static func settings(_ format: ExportFormat, depth: Int, space: ExportColorSpace) -> ExportSettings {
        var settings = ExportSettings(format: format).with(bitDepth: depth).with(colorSpace: space)
        if format.offersLosslessChoice { settings = settings.with(lossless: true) }
        if settings.qualityPercent != nil { settings = settings.with(qualityPercent: 100) }
        return settings
    }

    // MARK: Tests

    @Test("The profile: ICC v4.3 display RGB; TruongRoom's description; BT.2020 colorants (Bradford to D50) and the D50 white; para type 0, g 2.4 on all three channels; its SHA is pinned")
    func profile() throws {
        let icc = try #require(ICC(Rec2020Gamma24Profile.data))
        #expect(icc.version == 4 && icc.profileClass == "mntr")
        #expect(icc.description == "TruongRoom Rec.2020 (gamma 2.4)")
        #expect(Set(icc.tags) == ["desc", "cprt", "wtpt", "rXYZ", "gXYZ", "bXYZ", "rTRC", "gTRC", "bTRC", "chad"])
        for channel in ["rTRC", "gTRC", "bTRC"] {
            guard case .parametric(0, let parameters) = try #require(icc.curves[channel]) else {
                Issue.record("\(channel) is not para type 0")
                continue
            }
            #expect(abs(parameters[0] - 2.4) < 1e-4)
        }
        // The colorants recomputed from the BT.2020 chromaticities and D65, Bradford-adapted to D50.
        func xyz(_ x: Double, _ y: Double) -> [Double] { [x / y, 1, (1 - x - y) / y] }
        let primaries = [xyz(0.708, 0.292), xyz(0.170, 0.797), xyz(0.131, 0.046)]
        let d65 = xyz(0.3127, 0.3290), d50 = [0.9642, 1.0, 0.8249]
        func solve(_ m: [[Double]], _ v: [Double]) -> [Double] {
            let det = m[0][0] * (m[1][1] * m[2][2] - m[1][2] * m[2][1]) - m[0][1] * (m[1][0] * m[2][2] - m[1][2] * m[2][0])
                + m[0][2] * (m[1][0] * m[2][1] - m[1][1] * m[2][0])
            func replaced(_ column: Int) -> [[Double]] { m.enumerated().map { row in row.element.enumerated().map { $0.offset == column ? v[row.offset] : $0.element } } }
            func d(_ a: [[Double]]) -> Double {
                a[0][0] * (a[1][1] * a[2][2] - a[1][2] * a[2][1]) - a[0][1] * (a[1][0] * a[2][2] - a[1][2] * a[2][0]) + a[0][2] * (a[1][0] * a[2][1] - a[1][1] * a[2][0])
            }
            return (0..<3).map { d(replaced($0)) / det }
        }
        let columns = [[primaries[0][0], primaries[1][0], primaries[2][0]], [primaries[0][1], primaries[1][1], primaries[2][1]],
                       [primaries[0][2], primaries[1][2], primaries[2][2]]]
        let scale = solve(columns, d65)
        let bradford = [[0.8951, 0.2664, -0.1614], [-0.7502, 1.7135, 0.0367], [0.0389, -0.0685, 1.0296]]
        let inverse = [[0.9869929, -0.1470543, 0.1599627], [0.4323053, 0.5183603, 0.0492912], [-0.0085287, 0.0400428, 0.9684867]]
        func multiply(_ m: [[Double]], _ v: [Double]) -> [Double] { m.map { $0[0] * v[0] + $0[1] * v[1] + $0[2] * v[2] } }
        let source = multiply(bradford, d65), target = multiply(bradford, d50)
        for (index, name) in ["rXYZ", "gXYZ", "bXYZ"].enumerated() {
            let colorant = primaries[index].map { $0 * scale[index] }
            let cone = multiply(bradford, colorant)
            let adapted = multiply(inverse, (0..<3).map { cone[$0] * target[$0] / source[$0] })
            let stored = try #require(icc.colorants[name])
            #expect(zip(stored, adapted).allSatisfy { abs($0 - $1) < 0.0005 }, "\(name) \(stored) vs \(adapted)")
        }
        #expect(icc.colorants["wtpt"].map { zip($0, d50).allSatisfy { abs($0 - $1) < 0.0001 } } == true)
        #expect(Rec2020Gamma24Profile.sha256Hex == "3b8efa45619fb1fc4631b542bf246e6d74d3ae8cc6dff1a5909cff33966cb98b", "the profile's bytes are pinned (\(Rec2020Gamma24Profile.sha256Hex))")
        #expect(OutputColorSpaces.iccData(.rec2020BT709) == Rec2020Gamma24Profile.data)
        #expect(OutputColorSpaces.renderSpace(.rec2020BT709).colorSpace.name == CGColorSpace.itur_2020, "the pixels stay Core Image's itur_2020 encoding")
    }

    @Test("Every format × depth × space: linear 0.18 grey is the expected code and decodes back to 0.18 by the embedded profile read literally and by ImageIO; Rec.2020 is code 125 (8-bit) with TruongRoom's profile, and HEIC/AVIF carry it as their only colr",
          .enabled(if: photoImagingComputeMetallib != nil))
    func roundTrips() throws {
        let registry = EncoderRegistry()
        var rows: [[String: Any]] = []
        for format in registry.formats {
            for depth in format.bitDepths {
                for space in format.colorSpaces(bitDepth: depth) {
                    let settings = Self.settings(format, depth: depth, space: space)
                    let encoding = settings.colorEncoding
                    let raster = try Self.patchRaster(encoding, bits: settings.rasterBitDepth)
                    let label = "\(format.rawValue) \(depth)-bit \(space.rawValue)"
                    let rendered = Self.rasterCode(raster)
                    if encoding == .rec2020BT709 {
                        // The code Core Image's itur_2020 encoding gives 0.18: 0.18^(1/2.4).
                        let expected = pow(Self.grey, 1 / 2.4)
                        let step = settings.rasterBitDepth == 8 ? 1.0 / 255 : 8.0 / 65535
                        #expect(rendered.allSatisfy { abs($0 - expected) <= step }, "\(label): raster code \(rendered) vs \(expected)")
                        if settings.rasterBitDepth == 8 { #expect(rendered.allSatisfy { ($0 * 255).rounded() == 125 }, "\(label)") }
                    }
                    let sink = MemorySink()
                    _ = try registry.encoder(for: format).encode(raster, metadata: .requiredOnly(software: "ADR-110"), settings: settings,
                                                                 sink: .consumer(sink), isCancelled: { false })
                    let file = try Self.fileCodes(sink.data)
                    let lossy = settings.lossless != true && [ExportFormat.jpeg, .heic, .avif, .jxl].contains(format)
                    // One 8-bit code near 0.18 is about 0.0035 linear; lossy coders of a flat patch stay within one or two.
                    let tolerance = lossy || depth == 8 || depth == 10 ? 0.008 : 0.002
                    var literal: [Double] = []
                    if let data = file.icc, let icc = ICC(data) {
                        literal = zip(["rTRC", "gTRC", "bTRC"], file.codes).compactMap { icc.decode($0, $1) }
                        #expect(literal.count == 3 && literal.allSatisfy { abs($0 - Self.grey) <= tolerance },
                                "\(label): the embedded profile (\(icc.description)) read literally gives \(literal) for codes \(file.codes)")
                        if encoding == .rec2020BT709 {
                            #expect(icc.description == Rec2020Gamma24Profile.description, "\(label) embeds \(icc.description)")
                        }
                    } else {
                        // Only an untagged sRGB HEIC/AVIF (nclx 2/2/6) carries no profile; readers take it as sRGB.
                        #expect(encoding == .srgb && [ExportFormat.heic, .avif].contains(format), "\(label) carries no ICC profile")
                        let srgb = file.codes.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
                        #expect(srgb.allSatisfy { abs($0 - Self.grey) <= tolerance }, "\(label): sRGB by convention gives \(srgb)")
                        literal = srgb
                    }
                    let imageIO = try Self.imageIODecode(sink.data)
                    #expect(imageIO.allSatisfy { abs($0 - Self.grey) <= tolerance }, "\(label): ImageIO decodes \(imageIO)")
                    var colr: [String] = []
                    if [ExportFormat.heic, .avif].contains(format) {
                        colr = Self.colrBoxes(sink.data)
                        if encoding != .srgb {
                            #expect(colr == ["prof"], "\(label): exactly one ICC colr box and no nclx, found \(colr)")
                        }
                    }
                    rows.append(["format": format.rawValue, "bitDepth": depth, "colorSpace": space.rawValue, "encoding": encoding.rawValue,
                                 "rasterCode": rendered, "fileCodes": file.codes, "literalICC": literal, "imageIO": imageIO, "colr": colr])
                }
            }
        }
        #expect(rows.contains { ($0["encoding"] as? String) == "rec2020-bt709" })
        writeS21aEvidence("ADR110-round-trips.json", ["rows": rows, "grey": Self.grey, "profileSHA256": Rec2020Gamma24Profile.sha256Hex])
    }
}
