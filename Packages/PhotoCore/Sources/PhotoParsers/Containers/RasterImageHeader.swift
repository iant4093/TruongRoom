/// What the header of a PNG or JPEG file declares (S21c: user-chosen watermark images). The
/// header is read **before** any pixel is decoded, so a decompression bomb (a small file that
/// declares a huge image) is refused without allocating for it.
public struct RasterImageHeader: Sendable, Hashable {
    public enum Format: String, Sendable, Hashable {
        case png
        case jpeg
    }

    public let format: Format
    public let width: Int
    public let height: Int
    /// Bits per sample (PNG 1, 2, 4, 8 or 16; JPEG 8 or 12).
    public let bitDepth: Int
    /// Channels of the coded image (PNG: 1 gray, 2 gray+alpha, 3 RGB, 4 RGBA, 1 palette; JPEG 1 or 3).
    public let channels: Int
    /// An alpha channel or a `tRNS` chunk (PNG); never for JPEG.
    public let hasAlpha: Bool
    /// PNG palette image (color type 3).
    public let isPalette: Bool
    /// PNG `iCCP`, JPEG APP2 `ICC_PROFILE`.
    public let hasICCProfile: Bool
    /// PNG `sRGB` chunk.
    public let declaresSRGB: Bool
    /// Exif orientation in a JPEG APP1 segment (1 when absent).
    public let orientation: Int
    /// PNG Adam7 or progressive JPEG.
    public let interlaced: Bool

    public var pixels: Int { width * height }
}

/// A bounded reader of PNG and JPEG headers. PNG: the signature, `IHDR` (with its CRC), then every
/// chunk up to the first `IDAT` (CRCs checked, at most 1,024 chunks); JPEG: markers up to the first
/// frame header (at most 4,096 segments), with Exif orientation and ICC presence noted. Every length
/// is checked against the input with 64-bit arithmetic before it is used; nothing is allocated in
/// proportion to a declared size. Every rejection is a typed ``ParseFailure``.
public enum RasterImageHeaderReader {
    public static let maximumChunks = 1024
    public static let maximumSegments = 4096
    /// PNG's own limit on a side (2^31 − 1).
    public static let maximumPNGSide = 0x7FFF_FFFF
    static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    /// The header of `bytes` (the whole file, or at least everything up to the first image data).
    /// An image of more than `maximumPixels` is `limitExceeded`.
    public static func header(_ bytes: [UInt8], maximumPixels: Int) throws(ParseFailure) -> RasterImageHeader {
        if bytes.count >= 8, Array(bytes[0..<8]) == pngSignature {
            return try png(bytes, maximumPixels: maximumPixels)
        }
        if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF {
            return try jpeg(bytes, maximumPixels: maximumPixels)
        }
        throw ParseFailure(.unsupported, "not a PNG or JPEG file")
    }

    // MARK: PNG

    static func png(_ bytes: [UInt8], maximumPixels: Int) throws(ParseFailure) -> RasterImageHeader {
        var offset = 8
        var width = 0, height = 0, depth = 0, colorType = 0, interlace = 0
        var hasICC = false, hasSRGB = false, hasTransparency = false, sawPalette = false
        var chunks = 0
        while true {
            chunks += 1
            guard chunks <= maximumChunks else { throw ParseFailure(.limitExceeded, "more than 1,024 chunks before the image data") }
            guard offset + 12 <= bytes.count else { throw ParseFailure(.malformed, "the file ends before the image data", offset: offset) }
            let length = Int(try u32be(bytes, offset))
            guard length <= 0x7FFF_FFFF else { throw ParseFailure(.malformed, "chunk length over 2^31 - 1", offset: offset) }
            let type = Array(bytes[(offset + 4)..<(offset + 8)])
            guard type.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }) else {
                throw ParseFailure(.malformed, "chunk type is not four letters", offset: offset)
            }
            let dataStart = offset + 8
            guard length <= bytes.count - dataStart - 4 else { throw ParseFailure(.malformed, "chunk runs past the end of the file", offset: offset) }
            let dataEnd = dataStart + length
            let name = String(decoding: type, as: UTF8.self)
            if chunks == 1 {
                guard name == "IHDR", length == 13 else { throw ParseFailure(.malformed, "the first chunk is not a 13-byte IHDR", offset: offset) }
            } else if name == "IHDR" {
                throw ParseFailure(.malformed, "a second IHDR", offset: offset)
            }
            if name != "IDAT" {
                let stored = try u32be(bytes, dataEnd)
                guard crc32(bytes, offset + 4, dataEnd) == stored else { throw ParseFailure(.integrity, "chunk CRC does not match", offset: offset) }
            }
            switch name {
            case "IHDR":
                width = Int(try u32be(bytes, dataStart))
                height = Int(try u32be(bytes, dataStart + 4))
                depth = Int(bytes[dataStart + 8])
                colorType = Int(bytes[dataStart + 9])
                let compression = bytes[dataStart + 10], filter = bytes[dataStart + 11]
                interlace = Int(bytes[dataStart + 12])
                guard width >= 1, height >= 1, width <= maximumPNGSide, height <= maximumPNGSide else {
                    throw ParseFailure(.malformed, "image size is zero or over 2^31 - 1")
                }
                let allowed: [Int: [Int]] = [0: [1, 2, 4, 8, 16], 2: [8, 16], 3: [1, 2, 4, 8], 4: [8, 16], 6: [8, 16]]
                guard let depths = allowed[colorType], depths.contains(depth) else {
                    throw ParseFailure(.malformed, "color type \(colorType) with bit depth \(depth) is not a PNG combination")
                }
                guard compression == 0, filter == 0, interlace <= 1 else { throw ParseFailure(.malformed, "unknown compression, filter or interlace") }
                let product = width.multipliedReportingOverflow(by: height)
                guard !product.overflow, product.partialValue <= maximumPixels else {
                    throw ParseFailure(.limitExceeded, "the header declares more pixels than allowed")
                }
            case "PLTE":
                guard colorType == 3 || colorType == 2 || colorType == 6 else { throw ParseFailure(.malformed, "PLTE in a gray image", offset: offset) }
                guard length > 0, length % 3 == 0, length <= 768 else { throw ParseFailure(.malformed, "PLTE length", offset: offset) }
                sawPalette = true
            case "tRNS":
                guard colorType == 0 || colorType == 2 || colorType == 3 else { throw ParseFailure(.malformed, "tRNS with an alpha channel", offset: offset) }
                hasTransparency = true
            case "iCCP":
                guard length >= 3 else { throw ParseFailure(.malformed, "iCCP too short", offset: offset) }
                hasICC = true
            case "sRGB":
                guard length == 1 else { throw ParseFailure(.malformed, "sRGB chunk length", offset: offset) }
                hasSRGB = true
            case "IDAT":
                if colorType == 3, !sawPalette { throw ParseFailure(.malformed, "palette image without PLTE") }
                let channels: Int
                switch colorType {
                case 0, 3: channels = 1
                case 4: channels = 2
                case 2: channels = 3
                default: channels = 4
                }
                return RasterImageHeader(
                    format: .png, width: width, height: height, bitDepth: depth, channels: channels,
                    hasAlpha: colorType == 4 || colorType == 6 || hasTransparency, isPalette: colorType == 3, hasICCProfile: hasICC,
                    declaresSRGB: hasSRGB, orientation: 1, interlaced: interlace == 1
                )
            case "IEND":
                throw ParseFailure(.malformed, "IEND before any image data", offset: offset)
            default:
                // A critical chunk this reader does not know (uppercase first letter) is refused.
                if (65...90).contains(type[0]) { throw ParseFailure(.unsupported, "unknown critical chunk", offset: offset) }
            }
            offset = dataEnd + 4
        }
    }

    // MARK: JPEG

    static func jpeg(_ bytes: [UInt8], maximumPixels: Int) throws(ParseFailure) -> RasterImageHeader {
        var offset = 2
        var hasICC = false
        var orientation = 1
        var segments = 0
        while true {
            segments += 1
            guard segments <= maximumSegments else { throw ParseFailure(.limitExceeded, "more than 4,096 segments before the frame header") }
            guard offset < bytes.count, bytes[offset] == 0xFF else { throw ParseFailure(.malformed, "expected a marker", offset: offset) }
            var cursor = offset
            var fills = 0
            while cursor < bytes.count, bytes[cursor] == 0xFF {
                cursor += 1
                fills += 1
                guard fills <= 64 else { throw ParseFailure(.malformed, "too many fill bytes", offset: offset) }
            }
            guard cursor < bytes.count else { throw ParseFailure(.malformed, "the file ends before the frame header", offset: offset) }
            let marker = bytes[cursor]
            cursor += 1
            if marker == 0x01 || (0xD0...0xD7).contains(marker) {
                offset = cursor
                continue
            }
            guard marker != 0xD8, marker != 0xD9, marker != 0x00 else { throw ParseFailure(.malformed, "unexpected marker before the frame header", offset: offset) }
            guard marker != 0xDA else { throw ParseFailure(.malformed, "scan data before the frame header", offset: offset) }
            guard cursor + 2 <= bytes.count else { throw ParseFailure(.malformed, "segment length past the end", offset: offset) }
            let length = Int(bytes[cursor]) << 8 | Int(bytes[cursor + 1])
            guard length >= 2, length <= bytes.count - cursor else { throw ParseFailure(.malformed, "segment runs past the end of the file", offset: offset) }
            let start = cursor + 2
            let end = cursor + length
            switch marker {
            case 0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF:
                guard end - start >= 6 else { throw ParseFailure(.malformed, "frame header too short", offset: offset) }
                let precision = Int(bytes[start])
                let height = Int(bytes[start + 1]) << 8 | Int(bytes[start + 2])
                let width = Int(bytes[start + 3]) << 8 | Int(bytes[start + 4])
                let components = Int(bytes[start + 5])
                guard precision == 8 || precision == 12 else { throw ParseFailure(.unsupported, "JPEG precision \(precision)") }
                guard height >= 1 else { throw ParseFailure(.unsupported, "JPEG height defined later (DNL)") }
                guard width >= 1 else { throw ParseFailure(.malformed, "JPEG width 0") }
                guard components == 1 || components == 3 else { throw ParseFailure(.unsupported, "JPEG with \(components) components (CMYK is not supported)") }
                guard end - start >= 6 + 3 * components else { throw ParseFailure(.malformed, "frame header shorter than its components", offset: offset) }
                guard width * height <= maximumPixels else { throw ParseFailure(.limitExceeded, "the header declares more pixels than allowed") }
                guard [0xC0, 0xC1, 0xC2].contains(marker) else { throw ParseFailure(.unsupported, "lossless, hierarchical or arithmetic JPEG") }
                return RasterImageHeader(
                    format: .jpeg, width: width, height: height, bitDepth: precision, channels: components, hasAlpha: false, isPalette: false,
                    hasICCProfile: hasICC, declaresSRGB: false, orientation: orientation, interlaced: marker == 0xC2
                )
            case 0xE1:
                let exif: [UInt8] = [0x45, 0x78, 0x69, 0x66, 0x00, 0x00]
                if end - start >= 6, Array(bytes[start..<(start + 6)]) == exif {
                    orientation = try exifOrientation(bytes, start + 6, end) ?? orientation
                }
            case 0xE2:
                let icc = Array("ICC_PROFILE".utf8) + [0]
                if end - start >= icc.count, Array(bytes[start..<(start + icc.count)]) == icc { hasICC = true }
            default:
                break
            }
            offset = end
        }
    }

    /// IFD0's orientation (tag 0x0112, SHORT, count 1) of a TIFF stream in `[start, end)`, or nil.
    static func exifOrientation(_ bytes: [UInt8], _ start: Int, _ end: Int) throws(ParseFailure) -> Int? {
        guard end - start >= 8 else { return nil }
        let little: Bool
        switch (bytes[start], bytes[start + 1]) {
        case (0x49, 0x49): little = true
        case (0x4D, 0x4D): little = false
        default: return nil
        }
        func u16(_ at: Int) -> Int? {
            guard at >= start, at + 2 <= end else { return nil }
            return little ? Int(bytes[at]) | Int(bytes[at + 1]) << 8 : Int(bytes[at]) << 8 | Int(bytes[at + 1])
        }
        func u32(_ at: Int) -> Int? {
            guard at >= start, at + 4 <= end else { return nil }
            let b = (Int(bytes[at]), Int(bytes[at + 1]), Int(bytes[at + 2]), Int(bytes[at + 3]))
            return little ? b.0 | b.1 << 8 | b.2 << 16 | b.3 << 24 : b.0 << 24 | b.1 << 16 | b.2 << 8 | b.3
        }
        guard u16(start + 2) == 42, let ifd = u32(start + 4), ifd >= 8, ifd <= end - start - 2, let count = u16(start + ifd) else { return nil }
        guard count <= 512 else { throw ParseFailure(.limitExceeded, "IFD0 with more than 512 entries") }
        for index in 0..<count {
            let entry = start + ifd + 2 + index * 12
            guard let tag = u16(entry), let type = u16(entry + 2), let values = u32(entry + 4) else { return nil }
            if tag == 0x0112 {
                guard type == 3, values == 1, let value = u16(entry + 8), (1...8).contains(value) else {
                    throw ParseFailure(.malformed, "Exif orientation is not a SHORT of 1…8")
                }
                return value
            }
        }
        return nil
    }

    // MARK: Helpers

    static func u32be(_ bytes: [UInt8], _ offset: Int) throws(ParseFailure) -> UInt32 {
        guard offset >= 0, offset + 4 <= bytes.count else { throw ParseFailure(.malformed, "read past the end", offset: offset) }
        return UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16 | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
    }

    static let crcTable: [UInt32] = (0..<256).map { index -> UInt32 in
        var value = UInt32(index)
        for _ in 0..<8 { value = (value & 1) != 0 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
        return value
    }

    /// CRC-32 (ISO 3309, as PNG uses it) of `bytes[start..<end]`.
    static func crc32(_ bytes: [UInt8], _ start: Int, _ end: Int) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for index in start..<end {
            crc = crcTable[Int((crc ^ UInt32(bytes[index])) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }
}
