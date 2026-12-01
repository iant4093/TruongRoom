/// What the `meta` box of a HEIF or AVIF still image declares (ISO/IEC 14496-12, 23008-12; the
/// AV1 and HEVC configuration records). S21a reads it back from every HEIC and AVIF the app
/// exports, because ImageIO's decoded bit depth and color space do not show the coded stream's
/// depth (`av1C` / `hvcC` / `pixi`), whether an ICC profile or only an `nclx` triple was written,
/// or whether a rotation box is present (ADR-038: pixels are upright, no rotation box).
public struct ISOBMFFImageFacts: Sendable, Hashable {
    public struct NCLX: Sendable, Hashable {
        public let primaries: Int
        public let transfer: Int
        public let matrix: Int
        public let fullRange: Bool

        public init(primaries: Int, transfer: Int, matrix: Int, fullRange: Bool) {
            self.primaries = primaries
            self.transfer = transfer
            self.matrix = matrix
            self.fullRange = fullRange
        }
    }

    /// The major brand ("heic", "avif", …).
    public var majorBrand: String
    /// The primary item's type ("grid" for ImageIO's tiled images, "hvc1", "av01").
    public var primaryItemType: String?
    /// The primary item's `ispe` size.
    public var width: Int?
    public var height: Int?
    /// The primary item's `pixi` bits per channel (empty when absent).
    public var channelBits: [Int]
    /// "av1C" or "hvcC" when the file has such configuration records.
    public var codec: String?
    /// The distinct coded bit depths of every configuration record, ascending.
    public var codecBitDepths: [Int]
    /// The distinct chroma formats ("4:2:0", "4:2:2", "4:4:4", "4:0:0"), sorted.
    public var chromaFormats: [String]
    /// ICC profiles (`colr` of type `prof` or `rICC`) on the primary item.
    public var iccProfileCount: Int
    /// The byte length of the first such profile.
    public var iccProfileBytes: Int?
    /// `colr nclx` triples on the primary item.
    public var nclx: [NCLX]
    /// Every `irot` angle in the file, in quarter turns (0 = upright).
    public var rotations: [Int]
    /// The number of `imir` (mirror) properties in the file.
    public var mirrorCount: Int
    public var exifItemCount: Int
    public var xmpItemCount: Int
    public var itemCount: Int

    /// The coded stream's bit depth when the file states exactly one, consistently: every
    /// configuration record has it and so does every `pixi` channel of the primary item.
    public var streamBitDepth: Int? {
        guard codecBitDepths.count == 1, let depth = codecBitDepths.first, channelBits.allSatisfy({ $0 == depth }) else { return nil }
        return depth
    }

    /// The single chroma format, when every configuration record agrees.
    public var chroma: String? { chromaFormats.count == 1 ? chromaFormats.first : nil }

    /// Quarter turns of a nonzero `irot`, or 1 for a mirror; 0 when a reader must apply neither.
    public var rotationOrMirror: Int { rotations.first { $0 != 0 } ?? (mirrorCount > 0 ? 1 : 0) }
}

/// A bounded reader of those facts. Input is the first bytes of a file and the file's length:
/// `ftyp` and `meta` come before `mdat` in the files ImageIO writes, so the pixel payload is never
/// loaded. Every length is checked against its parent with 64-bit arithmetic before any slice;
/// counts are capped; nothing is allocated in proportion to a declared size. Every rejection is a
/// typed ``ParseFailure``.
public enum ISOBMFFImageReader {
    /// The most bytes a caller needs to supply (the `meta` box must end within them).
    public static let maximumPrefixBytes = 8 << 20
    public static let maximumTopLevelBoxes = 64
    public static let maximumProperties = 4096
    public static let maximumItems = 65_536
    public static let maximumAssociations = 1 << 20

    enum Property {
        case size(width: Int, height: Int)
        case channelBits([Int])
        case icc(bytes: Int)
        case nclx(ISOBMFFImageFacts.NCLX)
        case otherColor
        case av1(depth: Int, chroma: String)
        case hevc(depth: Int, chroma: String)
        case rotation(Int)
        case mirror
        case other
    }

    struct Box {
        let type: String
        let start: Int
        let end: Int
    }

    public static func facts(prefix bytes: [UInt8], fileLength: Int) throws(ParseFailure) -> ISOBMFFImageFacts {
        guard fileLength >= bytes.count, bytes.count >= 16 else { throw ParseFailure(.malformed, "shorter than an ISOBMFF header") }
        guard bytes.count <= maximumPrefixBytes else { throw ParseFailure(.limitExceeded, "prefix over 8 MiB") }
        var offset = 0
        var majorBrand: String?
        var meta: Box?
        var count = 0
        while offset + 8 <= bytes.count, meta == nil {
            count += 1
            guard count <= maximumTopLevelBoxes else { throw ParseFailure(.limitExceeded, "more than 64 top-level boxes before meta") }
            var size = Int(try u32(bytes, offset))
            let type = try fourCC(bytes, offset + 4)
            var header = 8
            if size == 1 {
                guard offset + 16 <= bytes.count else { break }
                let large = try u64(bytes, offset + 8)
                guard large <= UInt64(fileLength) else { throw ParseFailure(.malformed, "box larger than the file", offset: offset) }
                size = Int(large)
                header = 16
            } else if size == 0 {
                size = fileLength - offset
            }
            guard size >= header, size <= fileLength - offset else { throw ParseFailure(.malformed, "box size outside the file", offset: offset) }
            if count == 1 {
                guard type == "ftyp", size >= header + 8, offset + size <= bytes.count else {
                    throw ParseFailure(.malformed, "the file does not start with a complete ftyp box")
                }
                majorBrand = try fourCC(bytes, offset + header)
            } else if type == "meta" {
                guard offset + size <= bytes.count else { throw ParseFailure(.limitExceeded, "the meta box does not end within the first 8 MiB") }
                guard size >= header + 4 else { throw ParseFailure(.malformed, "meta box too short", offset: offset) }
                meta = Box(type: type, start: offset + header + 4, end: offset + size)
            }
            offset += size
        }
        guard let majorBrand, let meta else { throw ParseFailure(.malformed, "no meta box") }

        var primaryItem: UInt32?
        var itemTypes: [UInt32: String] = [:]
        var xmpItems = 0
        var properties: [Property] = []
        var associations: [UInt32: [Int]] = [:]
        var associationCount = 0
        for box in try children(bytes, meta.start, meta.end) {
            switch box.type {
            case "pitm":
                let version = try u8(bytes, box.start, box.end)
                if version == 0 {
                    primaryItem = UInt32(try u16(bytes, box.start + 4, box.end))
                } else {
                    primaryItem = try u32(bytes, box.start + 4, box.end)
                }
            case "iinf":
                let version = try u8(bytes, box.start, box.end)
                let first = box.start + 4 + (version == 0 ? 2 : 4)
                guard first <= box.end else { throw ParseFailure(.malformed, "iinf too short", offset: box.start) }
                for entry in try children(bytes, first, box.end) where entry.type == "infe" {
                    let entryVersion = try u8(bytes, entry.start, entry.end)
                    guard entryVersion >= 2 else { continue }
                    let identifier: UInt32
                    let typeAt: Int
                    if entryVersion == 2 {
                        identifier = UInt32(try u16(bytes, entry.start + 4, entry.end))
                        typeAt = entry.start + 8
                    } else {
                        identifier = try u32(bytes, entry.start + 4, entry.end)
                        typeAt = entry.start + 10
                    }
                    guard typeAt + 4 <= entry.end else { throw ParseFailure(.malformed, "infe too short", offset: entry.start) }
                    let itemType = try fourCC(bytes, typeAt)
                    guard itemTypes.count < maximumItems else { throw ParseFailure(.limitExceeded, "more than 65,536 items") }
                    itemTypes[identifier] = itemType
                    if itemType == "mime" {
                        // item_name, then content_type: two NUL-terminated strings.
                        var cursor = typeAt + 4
                        while cursor < entry.end, bytes[cursor] != 0 { cursor += 1 }
                        cursor += 1
                        let contentStart = min(cursor, entry.end)
                        var contentEnd = contentStart
                        while contentEnd < entry.end, bytes[contentEnd] != 0 { contentEnd += 1 }
                        if contains(bytes, contentStart, contentEnd, Array("rdf+xml".utf8)) { xmpItems += 1 }
                    }
                }
            case "iprp":
                for inner in try children(bytes, box.start, box.end) {
                    if inner.type == "ipco" {
                        for propertyBox in try children(bytes, inner.start, inner.end) {
                            guard properties.count < maximumProperties else { throw ParseFailure(.limitExceeded, "more than 4,096 item properties") }
                            properties.append(try property(bytes, propertyBox))
                        }
                    } else if inner.type == "ipma" {
                        let version = try u8(bytes, inner.start, inner.end)
                        let wideIndex = (try u8(bytes, inner.start + 3, inner.end) & 1) == 1
                        var cursor = inner.start + 4
                        let entries = try u32(bytes, cursor, inner.end)
                        cursor += 4
                        for _ in 0..<entries {
                            let item: UInt32
                            if version < 1 {
                                item = UInt32(try u16(bytes, cursor, inner.end))
                                cursor += 2
                            } else {
                                item = try u32(bytes, cursor, inner.end)
                                cursor += 4
                            }
                            let associated = Int(try u8(bytes, cursor, inner.end))
                            cursor += 1
                            for _ in 0..<associated {
                                let index: Int
                                if wideIndex {
                                    index = Int(try u16(bytes, cursor, inner.end) & 0x7FFF)
                                    cursor += 2
                                } else {
                                    index = Int(try u8(bytes, cursor, inner.end) & 0x7F)
                                    cursor += 1
                                }
                                associationCount += 1
                                guard associationCount <= maximumAssociations else { throw ParseFailure(.limitExceeded, "too many property associations") }
                                associations[item, default: []].append(index)
                            }
                        }
                    }
                }
            default:
                break
            }
        }
        guard let primaryItem else { throw ParseFailure(.malformed, "no primary item") }

        var facts = ISOBMFFImageFacts(
            majorBrand: majorBrand, primaryItemType: itemTypes[primaryItem], width: nil, height: nil, channelBits: [], codec: nil,
            codecBitDepths: [], chromaFormats: [], iccProfileCount: 0, iccProfileBytes: nil, nclx: [], rotations: [], mirrorCount: 0,
            exifItemCount: itemTypes.values.filter { $0 == "Exif" }.count, xmpItemCount: xmpItems, itemCount: itemTypes.count
        )
        for index in associations[primaryItem] ?? [] {
            guard index >= 1, index <= properties.count else { throw ParseFailure(.malformed, "a property association points outside ipco") }
            switch properties[index - 1] {
            case .size(let width, let height):
                if facts.width == nil {
                    facts.width = width
                    facts.height = height
                }
            case .channelBits(let bits):
                if facts.channelBits.isEmpty { facts.channelBits = bits }
            case .icc(let length):
                facts.iccProfileCount += 1
                if facts.iccProfileBytes == nil { facts.iccProfileBytes = length }
            case .nclx(let triple):
                facts.nclx.append(triple)
            default:
                break
            }
        }
        var depths: Set<Int> = []
        var chroma: Set<String> = []
        for entry in properties {
            switch entry {
            case .av1(let depth, let format):
                facts.codec = facts.codec ?? "av1C"
                depths.insert(depth)
                chroma.insert(format)
            case .hevc(let depth, let format):
                facts.codec = facts.codec ?? "hvcC"
                depths.insert(depth)
                chroma.insert(format)
            case .rotation(let quarterTurns):
                facts.rotations.append(quarterTurns)
            case .mirror:
                facts.mirrorCount += 1
            default:
                break
            }
        }
        facts.codecBitDepths = depths.sorted()
        facts.chromaFormats = chroma.sorted()
        return facts
    }

    // MARK: Boxes

    /// The boxes exactly filling `[start, end)`.
    static func children(_ bytes: [UInt8], _ start: Int, _ end: Int) throws(ParseFailure) -> [Box] {
        guard start >= 0, start <= end, end <= bytes.count else { throw ParseFailure(.malformed, "box range outside the input") }
        var boxes: [Box] = []
        var offset = start
        while offset < end {
            guard end - offset >= 8 else { throw ParseFailure(.malformed, "bytes after the last box", offset: offset) }
            var size = Int(try u32(bytes, offset))
            let type = try fourCC(bytes, offset + 4)
            var header = 8
            if size == 1 {
                guard end - offset >= 16 else { throw ParseFailure(.malformed, "truncated large box header", offset: offset) }
                let large = try u64(bytes, offset + 8)
                guard large <= UInt64(end - offset) else { throw ParseFailure(.malformed, "box larger than its parent", offset: offset) }
                size = Int(large)
                header = 16
            } else if size == 0 {
                size = end - offset
            }
            guard size >= header, size <= end - offset else { throw ParseFailure(.malformed, "box size outside its parent", offset: offset) }
            guard boxes.count < maximumItems + maximumProperties else { throw ParseFailure(.limitExceeded, "too many boxes") }
            boxes.append(Box(type: type, start: offset + header, end: offset + size))
            offset += size
        }
        return boxes
    }

    static func property(_ bytes: [UInt8], _ box: Box) throws(ParseFailure) -> Property {
        switch box.type {
        case "ispe":
            let width = try u32(bytes, box.start + 4, box.end)
            let height = try u32(bytes, box.start + 8, box.end)
            return .size(width: Int(width), height: Int(height))
        case "pixi":
            let channels = Int(try u8(bytes, box.start + 4, box.end))
            guard box.start + 5 + channels <= box.end else { throw ParseFailure(.malformed, "pixi shorter than its channel count", offset: box.start) }
            return .channelBits((0..<channels).map { Int(bytes[box.start + 5 + $0]) })
        case "colr":
            guard box.start + 4 <= box.end else { throw ParseFailure(.malformed, "colr too short", offset: box.start) }
            let kind = try fourCC(bytes, box.start)
            if kind == "nclx" {
                let primaries = try u16(bytes, box.start + 4, box.end)
                let transfer = try u16(bytes, box.start + 6, box.end)
                let matrix = try u16(bytes, box.start + 8, box.end)
                let range = try u8(bytes, box.start + 10, box.end)
                return .nclx(ISOBMFFImageFacts.NCLX(primaries: Int(primaries), transfer: Int(transfer), matrix: Int(matrix), fullRange: range & 0x80 != 0))
            }
            if kind == "prof" || kind == "rICC" { return .icc(bytes: box.end - box.start - 4) }
            return .otherColor
        case "av1C":
            let marker = try u8(bytes, box.start, box.end)
            guard marker == 0x81 else { throw ParseFailure(.unsupported, "av1C marker or version", offset: box.start) }
            let flags = try u8(bytes, box.start + 2, box.end)
            let high = flags & 0x40 != 0
            let twelve = flags & 0x20 != 0
            let monochrome = flags & 0x10 != 0
            let subX = flags & 0x08 != 0
            let subY = flags & 0x04 != 0
            let depth = high ? (twelve ? 12 : 10) : 8
            let chroma = monochrome ? "4:0:0" : (subX && subY ? "4:2:0" : (subX ? "4:2:2" : "4:4:4"))
            return .av1(depth: depth, chroma: chroma)
        case "hvcC":
            let chromaIndex = Int(try u8(bytes, box.start + 16, box.end) & 0x03)
            let luma = Int(try u8(bytes, box.start + 17, box.end) & 0x07) + 8
            let chromaDepth = Int(try u8(bytes, box.start + 18, box.end) & 0x07) + 8
            guard luma == chromaDepth else { throw ParseFailure(.unsupported, "hvcC luma and chroma depths differ", offset: box.start) }
            return .hevc(depth: luma, chroma: ["4:0:0", "4:2:0", "4:2:2", "4:4:4"][chromaIndex])
        case "irot":
            return .rotation(Int(try u8(bytes, box.start, box.end) & 0x03))
        case "imir":
            return .mirror
        default:
            return .other
        }
    }

    // MARK: Bounded big-endian reads

    static func u8(_ bytes: [UInt8], _ offset: Int, _ end: Int) throws(ParseFailure) -> UInt8 {
        guard offset >= 0, offset < end, end <= bytes.count else { throw ParseFailure(.malformed, "read past the end of a box", offset: offset) }
        return bytes[offset]
    }

    static func u16(_ bytes: [UInt8], _ offset: Int, _ end: Int) throws(ParseFailure) -> UInt16 {
        guard offset >= 0, offset <= end - 2, end <= bytes.count else { throw ParseFailure(.malformed, "read past the end of a box", offset: offset) }
        return UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }

    static func u32(_ bytes: [UInt8], _ offset: Int, _ end: Int) throws(ParseFailure) -> UInt32 {
        guard offset >= 0, offset <= end - 4, end <= bytes.count else { throw ParseFailure(.malformed, "read past the end of a box", offset: offset) }
        return UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16 | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
    }

    static func u32(_ bytes: [UInt8], _ offset: Int) throws(ParseFailure) -> UInt32 {
        try u32(bytes, offset, bytes.count)
    }

    static func u64(_ bytes: [UInt8], _ offset: Int) throws(ParseFailure) -> UInt64 {
        guard offset >= 0, offset <= bytes.count - 8 else { throw ParseFailure(.malformed, "read past the end of the input", offset: offset) }
        var value: UInt64 = 0
        for index in 0..<8 { value = value << 8 | UInt64(bytes[offset + index]) }
        return value
    }

    /// Four bytes as text; a byte outside printable ASCII becomes "?" (types are compared, never trusted).
    static func fourCC(_ bytes: [UInt8], _ offset: Int) throws(ParseFailure) -> String {
        guard offset >= 0, offset <= bytes.count - 4 else { throw ParseFailure(.malformed, "read past the end of the input", offset: offset) }
        var text = ""
        for index in 0..<4 {
            let byte = bytes[offset + index]
            text.unicodeScalars.append(byte >= 0x20 && byte < 0x7F ? Unicode.Scalar(byte) : "?")
        }
        return text
    }

    static func contains(_ bytes: [UInt8], _ start: Int, _ end: Int, _ needle: [UInt8]) -> Bool {
        guard start >= 0, end <= bytes.count, end - start >= needle.count else { return false }
        var offset = start
        while offset + needle.count <= end {
            var matches = true
            for index in 0..<needle.count where bytes[offset + index] != needle[index] {
                matches = false
                break
            }
            if matches { return true }
            offset += 1
        }
        return false
    }
}
