/// A Lightroom Smart Preview's container (S23c; ADR-054.2; docs/13:64: a lossy DNG of at most
/// 2560 px). No real Smart Preview has been observed yet (the user's catalog has none; E-SP is
/// phase 2), so this reader checks only what the DNG 1.x / TIFF 6.0 structure requires of any DNG
/// before CIRAWFilter is allowed to see the bytes, and records what it found:
///
/// - size 8 B … ``maximumBytes``; classic TIFF header `II*\0` or `MM\0*` (BigTIFF is `unsupported`);
/// - IFD0, its next-IFD chain and its SubIFDs (tag 330), breadth first: ≤ ``maximumIFDs`` IFDs,
///   ≤ ``maximumEntries`` entries each, every offset and every value block inside the file (64-bit
///   arithmetic), no IFD visited twice (a loop is `malformed`);
/// - IFD0 holds DNGVersion (tag 50706, 4 BYTEs, major version 1);
/// - a main image IFD (NewSubfileType 0) with PhotometricInterpretation CFA (32803) or LinearRaw
///   (34892), both sides 1 … `maximumLongEdge`, BitsPerSample 8…16, SamplesPerPixel 1…4, and a
///   compression this build knows (1 none, 7 JPEG, 8 Deflate, 34892 lossy JPEG, 52546 JPEG XL);
/// - its strips or tiles: offsets and byte counts of equal count (1 … 65,536), each block non-empty
///   and inside the file.
///
/// Unknown entry types are skipped (TIFF 6.0 readers must ignore them). Nothing is decoded here.
public enum SmartPreviewDNG {
    public static let maximumBytes = 32 << 20
    public static let maximumIFDs = 16
    public static let maximumEntries = 512
    public static let maximumBlocks = 65536
    static let knownCompressions: [Int: String] = [1: "uncompressed", 7: "jpeg", 8: "deflate", 34892: "lossy-jpeg", 52546: "jpeg-xl"]

    public struct Facts: Sendable, Hashable {
        public let width: Int
        public let height: Int
        public let compression: Int
        public let photometric: Int
        public let bitsPerSample: Int
        public let samplesPerPixel: Int
        /// DNGVersion's four bytes.
        public let dngVersion: [UInt8]
        public let uniqueCameraModel: String?
        public let orientation: Int
        public let tiled: Bool

        public var longEdge: Int { max(width, height) }
        public var encoding: String { SmartPreviewDNG.knownCompressions[compression] ?? "unknown" }
    }

    struct Entry {
        let tag: Int
        let type: Int
        let count: Int
        /// Where the value bytes start (inline in the entry, or at the offset it names).
        let valueOffset: Int
    }

    struct Reader {
        let bytes: [UInt8]
        let littleEndian: Bool

        func u16(_ at: Int) throws(ParseFailure) -> Int {
            guard at >= 0, at + 2 <= bytes.count else { throw ParseFailure(.malformed, "a value runs past the end of the file", offset: at) }
            return littleEndian ? Int(bytes[at]) | Int(bytes[at + 1]) << 8 : Int(bytes[at]) << 8 | Int(bytes[at + 1])
        }

        func u32(_ at: Int) throws(ParseFailure) -> Int {
            guard at >= 0, at + 4 <= bytes.count else { throw ParseFailure(.malformed, "a value runs past the end of the file", offset: at) }
            let b0 = Int(bytes[at]), b1 = Int(bytes[at + 1]), b2 = Int(bytes[at + 2]), b3 = Int(bytes[at + 3])
            return littleEndian ? b0 | b1 << 8 | b2 << 16 | b3 << 24 : b0 << 24 | b1 << 16 | b2 << 8 | b3
        }

        static func typeSize(_ type: Int) -> Int? {
            switch type {
            case 1, 2, 6, 7: 1
            case 3, 8: 2
            case 4, 9, 11, 13: 4
            case 5, 10, 12: 8
            default: nil
            }
        }

        /// The entries of the IFD at `offset` and the next IFD's offset (0: none).
        func ifd(at offset: Int) throws(ParseFailure) -> ([Int: Entry], Int) {
            let count = try u16(offset)
            guard count >= 1, count <= SmartPreviewDNG.maximumEntries else { throw ParseFailure(.limitExceeded, "an IFD with 0 or over 512 entries", offset: offset) }
            let end = offset + 2 + count * 12
            guard end + 4 <= bytes.count else { throw ParseFailure(.malformed, "an IFD runs past the end of the file", offset: offset) }
            var entries: [Int: Entry] = [:]
            for index in 0..<count {
                let at = offset + 2 + index * 12
                let tag = try u16(at)
                let type = try u16(at + 2)
                let valueCount = try u32(at + 4)
                guard let size = Reader.typeSize(type) else { continue }
                let total = valueCount.multipliedReportingOverflow(by: size)
                guard !total.overflow, total.partialValue <= bytes.count else { throw ParseFailure(.malformed, "an entry larger than the file", offset: at) }
                let valueOffset: Int
                if total.partialValue <= 4 {
                    valueOffset = at + 8
                } else {
                    valueOffset = try u32(at + 8)
                    guard valueOffset >= 8, valueOffset <= bytes.count - total.partialValue else {
                        throw ParseFailure(.malformed, "an entry's values lie outside the file", offset: at)
                    }
                }
                guard entries[tag] == nil else { throw ParseFailure(.malformed, "a tag twice in one IFD", offset: at) }
                entries[tag] = Entry(tag: tag, type: type, count: valueCount, valueOffset: valueOffset)
            }
            return (entries, try u32(end))
        }

        /// The unsigned integer values of a SHORT, LONG or IFD entry (at most `limit`).
        func integers(_ entry: Entry, limit: Int) throws(ParseFailure) -> [Int] {
            guard entry.count >= 1, entry.count <= limit else { throw ParseFailure(.limitExceeded, "too many values in tag \(entry.tag)") }
            var values: [Int] = []
            values.reserveCapacity(entry.count)
            for index in 0..<entry.count {
                switch entry.type {
                case 3: values.append(try u16(entry.valueOffset + index * 2))
                case 4, 13: values.append(try u32(entry.valueOffset + index * 4))
                case 1: values.append(Int(bytes[entry.valueOffset + index]))
                default: throw ParseFailure(.malformed, "tag \(entry.tag) is not an unsigned integer", offset: entry.valueOffset)
                }
            }
            return values
        }

        func integer(_ entries: [Int: Entry], _ tag: Int) throws(ParseFailure) -> Int? {
            guard let entry = entries[tag] else { return nil }
            let values = try integers(entry, limit: 1)
            return values[0]
        }

        func ascii(_ entry: Entry, limit: Int) -> String? {
            guard entry.type == 2, entry.count >= 1, entry.count <= limit else { return nil }
            var text = Array(bytes[entry.valueOffset..<(entry.valueOffset + entry.count)])
            while text.last == 0 { text.removeLast() }
            guard text.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { return nil }
            return String(decoding: text, as: UTF8.self)
        }
    }

    public static func validate(_ bytes: [UInt8], maximumLongEdge: Int) throws(ParseFailure) -> Facts {
        guard bytes.count >= 8 else { throw ParseFailure(.malformed, "shorter than a TIFF header") }
        guard bytes.count <= maximumBytes else { throw ParseFailure(.limitExceeded, "a Smart Preview over 32 MiB") }
        let littleEndian: Bool
        switch (bytes[0], bytes[1]) {
        case (0x49, 0x49): littleEndian = true
        case (0x4D, 0x4D): littleEndian = false
        default: throw ParseFailure(.malformed, "not a TIFF byte order")
        }
        let reader = Reader(bytes: bytes, littleEndian: littleEndian)
        let magic = try reader.u16(2)
        if magic == 43 { throw ParseFailure(.unsupported, "BigTIFF") }
        guard magic == 42 else { throw ParseFailure(.malformed, "not a TIFF file") }

        var queue = [try reader.u32(4)]
        var visited = Set<Int>()
        var ifds: [[Int: Entry]] = []
        while !queue.isEmpty {
            let offset = queue.removeFirst()
            guard offset >= 8, offset < bytes.count else { throw ParseFailure(.malformed, "an IFD offset outside the file", offset: offset) }
            guard visited.insert(offset).inserted else { throw ParseFailure(.malformed, "an IFD loop", offset: offset) }
            guard ifds.count < maximumIFDs else { throw ParseFailure(.limitExceeded, "more than 16 IFDs") }
            let (entries, next) = try reader.ifd(at: offset)
            ifds.append(entries)
            if let subIFDs = entries[330] { queue += try reader.integers(subIFDs, limit: 8) }
            if next != 0 { queue.append(next) }
        }
        let first = ifds[0]
        guard let versionEntry = first[50706], versionEntry.type == 1, versionEntry.count == 4 else {
            throw ParseFailure(.malformed, "no DNGVersion in IFD0")
        }
        let version = Array(bytes[versionEntry.valueOffset..<(versionEntry.valueOffset + 4)])
        guard version[0] == 1 else { throw ParseFailure(.unsupported, "a DNG major version other than 1") }
        let model = first[50708].flatMap { reader.ascii($0, limit: 256) }
        let orientation = try reader.integer(first, 274) ?? 1
        guard (1...8).contains(orientation) else { throw ParseFailure(.malformed, "orientation out of 1…8") }

        var main: [Int: Entry]?
        for entries in ifds {
            let subfile = try reader.integer(entries, 254) ?? 0
            let photometric = try reader.integer(entries, 262)
            if subfile == 0, photometric == 32803 || photometric == 34892 {
                guard main == nil else { throw ParseFailure(.malformed, "more than one main image") }
                main = entries
            }
        }
        guard let image = main else { throw ParseFailure(.malformed, "no main raw image (NewSubfileType 0, CFA or LinearRaw)") }
        guard let width = try reader.integer(image, 256), let height = try reader.integer(image, 257) else {
            throw ParseFailure(.malformed, "the main image has no width or height")
        }
        guard width >= 1, height >= 1 else { throw ParseFailure(.malformed, "a zero image side") }
        guard max(width, height) <= maximumLongEdge else { throw ParseFailure(.limitExceeded, "a Smart Preview larger than its documented size") }
        let compression = try reader.integer(image, 259) ?? 1
        guard knownCompressions[compression] != nil else { throw ParseFailure(.unsupported, "compression \(compression)") }
        let photometric = try reader.integer(image, 262) ?? 0
        let samples = try reader.integer(image, 277) ?? 1
        guard (1...4).contains(samples) else { throw ParseFailure(.malformed, "SamplesPerPixel out of 1…4") }
        var bits = [1]
        if let entry = image[258] { bits = try reader.integers(entry, limit: 4) }
        guard bits.count == 1 || bits.count == samples, bits.allSatisfy({ (8...16).contains($0) }), Set(bits).count == 1 else {
            throw ParseFailure(.malformed, "BitsPerSample out of 8…16 or unequal")
        }

        let tiled = image[324] != nil || image[325] != nil
        let offsets: [Int]
        let counts: [Int]
        if tiled {
            guard let tileOffsets = image[324], let tileCounts = image[325],
                  let tileWidth = try reader.integer(image, 322), let tileLength = try reader.integer(image, 323), tileWidth >= 1, tileLength >= 1
            else { throw ParseFailure(.malformed, "incomplete tile tags") }
            offsets = try reader.integers(tileOffsets, limit: maximumBlocks)
            counts = try reader.integers(tileCounts, limit: maximumBlocks)
            let across = (width + tileWidth - 1) / tileWidth
            let down = (height + tileLength - 1) / tileLength
            let planes = (try reader.integer(image, 284) ?? 1) == 2 ? samples : 1
            guard across * down * planes == offsets.count else { throw ParseFailure(.malformed, "the tile count does not cover the image") }
        } else {
            guard let stripOffsets = image[273], let stripCounts = image[279] else { throw ParseFailure(.malformed, "no strips or tiles") }
            offsets = try reader.integers(stripOffsets, limit: maximumBlocks)
            counts = try reader.integers(stripCounts, limit: maximumBlocks)
        }
        guard offsets.count == counts.count else { throw ParseFailure(.malformed, "offsets and byte counts differ in number") }
        for (offset, count) in zip(offsets, counts) {
            guard count >= 1, offset >= 8, offset <= bytes.count - count else {
                throw ParseFailure(.malformed, "an image block lies outside the file", offset: offset)
            }
        }
        return Facts(width: width, height: height, compression: compression, photometric: photometric, bitsPerSample: bits[0],
                     samplesPerPixel: samples, dngVersion: version, uniqueCameraModel: model, orientation: orientation, tiled: tiled)
    }
}
