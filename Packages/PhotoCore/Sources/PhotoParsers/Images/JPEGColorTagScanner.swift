/// What a JPEG's header segments say about the meaning of its RGB values (S19d-1; ADR-047).
///
/// ImageIO reports the profile name "sRGB IEC61966-2.1" both for a JPEG that embeds an sRGB
/// profile and for one that carries no color information at all (it assumes sRGB), so the
/// rendered provider cannot tell from ImageIO alone whether to label a file "untagged, assumed
/// sRGB". This scanner answers that one question from the bytes before the first scan.
public struct JPEGColorTags: Sendable, Hashable {
    /// An APP2 `ICC_PROFILE` segment is present.
    public let hasICCProfile: Bool
    /// Exif `ColorSpace` (tag 0xA001): 1 = sRGB, 65535 = uncalibrated; nil when the tag, the
    /// Exif block or a readable TIFF structure is absent.
    public let exifColorSpace: Int?
    /// The scan reached the first start-of-scan or the end-of-image marker, so every header
    /// segment was seen. False when the given bytes end before that.
    public let headerComplete: Bool
    /// Marker segments read.
    public let segmentCount: Int

    public init(hasICCProfile: Bool, exifColorSpace: Int?, headerComplete: Bool, segmentCount: Int) {
        self.hasICCProfile = hasICCProfile
        self.exifColorSpace = exifColorSpace
        self.headerComplete = headerComplete
        self.segmentCount = segmentCount
    }

    /// The whole header was seen and nothing in it names a color space: no ICC profile and no
    /// Exif color space.
    public var isUntagged: Bool { headerComplete && !hasICCProfile && exifColorSpace == nil }
}

/// A bounded scanner of JPEG marker segments (ITU-T T.81 B.1) up to the first scan. It reads
/// only the given bytes (the caller passes the head of a file), never allocates from a
/// declared length, and visits each byte at most a constant number of times.
///
/// - not starting with SOI (FF D8), a byte that is not a marker where one must be, or a
///   segment length below 2 is `malformed`;
/// - more than ``maximumSegments`` segments is `limitExceeded`;
/// - input that ends inside a marker or a segment is **not** an error: the result has
///   `headerComplete == false` (the caller gave a prefix of a larger file);
/// - an Exif block whose TIFF structure cannot be followed yields `exifColorSpace == nil`.
public enum JPEGColorTagScanner {
    public static let maximumSegments = 4096
    public static let maximumIFDEntries = 1024
    static let iccSignature: [UInt8] = Array("ICC_PROFILE".utf8) + [0]
    static let exifSignature: [UInt8] = Array("Exif".utf8) + [0, 0]

    public static func scan(_ bytes: [UInt8]) throws(ParseFailure) -> JPEGColorTags {
        guard bytes.count >= 2, bytes[0] == 0xFF, bytes[1] == 0xD8 else {
            throw ParseFailure(.malformed, "not a JPEG: no start-of-image marker", offset: 0)
        }
        var index = 2
        var hasICC = false
        var colorSpace: Int?
        var segments = 0
        var complete = false
        while index < bytes.count {
            guard bytes[index] == 0xFF else { throw ParseFailure(.malformed, "expected a marker", offset: index) }
            // A marker is 0xFF, any number of 0xFF fill bytes, then its code.
            var code = index + 1
            while code < bytes.count, bytes[code] == 0xFF { code += 1 }
            guard code < bytes.count else { break }
            let marker = bytes[code]
            index = code + 1
            if marker == 0xDA || marker == 0xD9 {
                complete = true
                break
            }
            if marker == 0x01 || (0xD0...0xD7).contains(marker) { continue } // markers without a segment
            guard marker != 0x00, marker != 0xD8 else { throw ParseFailure(.malformed, "unexpected marker code", offset: code) }
            guard index + 2 <= bytes.count else { break }
            let length = Int(bytes[index]) << 8 | Int(bytes[index + 1])
            guard length >= 2 else { throw ParseFailure(.malformed, "segment length below 2", offset: index) }
            let dataStart = index + 2
            let dataEnd = index + length
            guard dataEnd <= bytes.count else { break }
            segments += 1
            guard segments <= maximumSegments else {
                throw ParseFailure(.limitExceeded, "more than \(maximumSegments) marker segments", offset: index)
            }
            if marker == 0xE2, hasPrefix(bytes, dataStart, dataEnd, iccSignature) {
                hasICC = true
            } else if marker == 0xE1, colorSpace == nil, hasPrefix(bytes, dataStart, dataEnd, exifSignature) {
                colorSpace = exifColorSpace(bytes, start: dataStart + exifSignature.count, end: dataEnd)
            }
            index = dataEnd
        }
        return JPEGColorTags(hasICCProfile: hasICC, exifColorSpace: colorSpace, headerComplete: complete, segmentCount: segments)
    }

    static func hasPrefix(_ bytes: [UInt8], _ start: Int, _ end: Int, _ prefix: [UInt8]) -> Bool {
        guard end - start >= prefix.count else { return false }
        for offset in 0..<prefix.count where bytes[start + offset] != prefix[offset] { return false }
        return true
    }

    /// Exif ColorSpace from the TIFF structure in `bytes[start..<end]`: IFD0 → the Exif IFD
    /// pointer (0x8769, LONG) → ColorSpace (0xA001, SHORT). Every read is bounds-checked
    /// against the segment; anything unexpected yields nil.
    static func exifColorSpace(_ bytes: [UInt8], start: Int, end: Int) -> Int? {
        guard end - start >= 8 else { return nil }
        let little: Bool
        if bytes[start] == 0x49, bytes[start + 1] == 0x49 {
            little = true
        } else if bytes[start] == 0x4D, bytes[start + 1] == 0x4D {
            little = false
        } else {
            return nil
        }
        func u16(_ offset: Int) -> Int? {
            guard offset >= start, offset <= end - 2 else { return nil }
            let a = Int(bytes[offset]), b = Int(bytes[offset + 1])
            return little ? a | b << 8 : a << 8 | b
        }
        func u32(_ offset: Int) -> Int? {
            guard offset >= start, offset <= end - 4 else { return nil }
            let a = Int(bytes[offset]), b = Int(bytes[offset + 1]), c = Int(bytes[offset + 2]), d = Int(bytes[offset + 3])
            return little ? a | b << 8 | c << 16 | d << 24 : a << 24 | b << 16 | c << 8 | d
        }
        /// The value of the first entry with `tag` and `type` (3 SHORT or 4 LONG, count 1) in the IFD at `ifd`.
        func entry(_ tag: Int, type: Int, ifd: Int) -> Int? {
            guard let count = u16(ifd), count <= maximumIFDEntries else { return nil }
            for position in 0..<count {
                let at = ifd + 2 + 12 * position
                guard let entryTag = u16(at) else { return nil }
                guard entryTag == tag else { continue }
                guard u16(at + 2) == type, u32(at + 4) == 1 else { return nil }
                return type == 3 ? u16(at + 8) : u32(at + 8)
            }
            return nil
        }
        guard u16(start + 2) == 42, let ifd0 = u32(start + 4), let exifIFD = entry(0x8769, type: 4, ifd: start + ifd0) else { return nil }
        return entry(0xA001, type: 3, ifd: start + exifIFD)
    }
}
