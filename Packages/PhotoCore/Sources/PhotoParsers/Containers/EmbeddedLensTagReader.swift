/// ADR-101: the in-file lens-correction facts the embedded-lens policy reads, from a RAW's own bytes (no
/// ImageIO, no maker-note library). Untrusted input: every read is bounded and anything malformed or out of
/// bounds is simply "absent".
///
/// What is read (tag locations confirmed with ExifTool 13.55 on the E-EMBEDDED-LENS survey files):
/// - **container**: DNG (DNGVersion 50706 in IFD0), Fujifilm RAF (`FUJIFILMCCD-RAW`), ORF (`IIRO`, `IIRS`,
///   `MMOR`), RW2 (`IIU`), other TIFF (`II*`/`MM*`), ISO base media (`ftyp` at 4: CR3);
/// - **Sony** ARW: tag 0x7036 DistortionCorrection (SHORT/SSHORT) in IFD0 or one of its SubIFDs (330) — the
///   raw SubIFD in practice;
/// - **Nikon** NEF: tag 0xC7D5 NikonNEFInfo (in IFD0 or a SubIFD) — `Nikon\0`, 4 version bytes, an embedded
///   TIFF whose tag 0x0005 DistortionInfo (≥ 5 bytes) holds DistortionCorrection at byte 4;
/// - **Fujifilm** RAF: the FujiIFD (big-endian offset at 0x64 of the RAF header), a TIFF whose tag 0xF000
///   points to a sub-IFD with 0xF00B GeometricDistortionParams (SRATIONAL ×N, N odd: one value, (N−1)/2
///   knots, (N−1)/2 coefficients; offsets relative to the FujiIFD start);
/// - **DNG**: OpcodeList3 (51022) of the main raw image (IFD0 when its NewSubfileType is 0, else the first
///   SubIFD with NewSubfileType 0): big-endian count, then per opcode id, DNG version, flags, parameter
///   byte count and parameters (DNG 1.6 §7).
public enum EmbeddedLensTagReader {
    public enum Container: String, Sendable, Hashable {
        case dng, raf, orf, rw2, tiff, isobmff, unknown
    }

    public struct DNGOpcode: Sendable, Hashable {
        public let id: UInt32
        public let flags: UInt32

        public init(id: UInt32, flags: UInt32) {
            self.id = id
            self.flags = flags
        }
    }

    /// The facts read; nil fields were absent or unreadable.
    public struct Tags: Sendable, Hashable {
        public var container: Container = .unknown
        public var sonyDistortionCorrection: Int?
        public var nikonDistortionCorrection: Int?
        public var fujifilmGeometryNonZero: Bool?
        public var dngOpcodeList3: [DNGOpcode]?

        public init() {}
    }

    public static let maximumEntries = 4096
    public static let maximumSubIFDs = 16
    /// OpcodeList3 is read whole up to this size (lens opcodes are a few hundred bytes).
    public static let maximumOpcodeListBytes = 1 << 20
    public static let maximumOpcodes = 1024
    /// NikonNEFInfo is a few hundred bytes.
    public static let maximumNikonInfoBytes = 1 << 16
    /// GeometricDistortionParams has 19, 23, 35 or 43 values.
    public static let maximumFujiValues = 255

    /// `read(offset, length)` returns exactly `length` bytes at `offset`, or nil.
    public static func read(_ read: @escaping (Int, Int) -> [UInt8]?) -> Tags {
        var tags = Tags()
        guard let head = read(0, 16), head.count == 16 else { return tags }
        if head.starts(with: Array("FUJIFILMCCD-RAW".utf8)) {
            tags.container = .raf
            tags.fujifilmGeometryNonZero = fujiGeometry(read)
            return tags
        }
        if head[4] == 0x66, head[5] == 0x74, head[6] == 0x79, head[7] == 0x70 { // "ftyp"
            tags.container = .isobmff
            return tags
        }
        guard let tiff = TIFFReader(read: read, base: 0) else { return tags }
        switch tiff.magic {
        case 0x4F52, 0x5352: tags.container = .orf
        case 0x0055: tags.container = .rw2
        default: tags.container = .tiff
        }
        guard let ifd0 = tiff.ifd(at: tiff.firstIFD) else { return tags }
        let subIFDs = tiff.subIFDs(of: ifd0).compactMap { tiff.ifd(at: $0) }
        let all = [ifd0] + subIFDs
        if tiff.magic == 42, ifd0[50706] != nil {
            tags.container = .dng
            let main = (tiff.integer(ifd0[254]) ?? 0) == 0 ? ifd0 : subIFDs.first { (tiff.integer($0[254]) ?? 0) == 0 }
            if let main, let entry = main[51022] { tags.dngOpcodeList3 = opcodes(tiff.bytes(of: entry, limit: maximumOpcodeListBytes)) }
            return tags
        }
        for ifd in all {
            if tags.sonyDistortionCorrection == nil, let entry = ifd[0x7036], entry.count == 1, entry.type == 3 || entry.type == 8 {
                tags.sonyDistortionCorrection = tiff.u16(entry.field, 0)
            }
            if tags.nikonDistortionCorrection == nil, let entry = ifd[0xC7D5] {
                tags.nikonDistortionCorrection = nikonDistortion(tiff.bytes(of: entry, limit: maximumNikonInfoBytes))
            }
        }
        return tags
    }

    /// The same over bytes in memory (tests, fuzzing).
    public static func read(_ bytes: [UInt8]) -> Tags {
        read { offset, length in
            guard offset >= 0, length >= 0, offset <= bytes.count, length <= bytes.count - offset else { return nil }
            return Array(bytes[offset..<(offset + length)])
        }
    }

    // MARK: Formats

    /// DNG 1.6 §7: big-endian always.
    static func opcodes(_ data: [UInt8]?) -> [DNGOpcode]? {
        guard let data, data.count >= 4 else { return nil }
        func u32(_ at: Int) -> UInt32 {
            UInt32(data[at]) << 24 | UInt32(data[at + 1]) << 16 | UInt32(data[at + 2]) << 8 | UInt32(data[at + 3])
        }
        let count = Int(u32(0))
        guard count <= maximumOpcodes else { return nil }
        var list: [DNGOpcode] = []
        var at = 4
        for _ in 0..<count {
            guard at + 16 <= data.count else { return nil }
            let id = u32(at)
            let flags = u32(at + 8)
            let length = Int(u32(at + 12))
            list.append(DNGOpcode(id: id, flags: flags))
            guard length <= data.count - (at + 16) else { return nil }
            at += 16 + length
        }
        return list
    }

    /// NikonNEFInfo: "Nikon\0" + 4 bytes + a TIFF; DistortionInfo (0x0005) byte 4.
    static func nikonDistortion(_ data: [UInt8]?) -> Int? {
        guard let data, data.count > 18, data.starts(with: [0x4E, 0x69, 0x6B, 0x6F, 0x6E, 0x00]) else { return nil }
        let inner = Array(data[10...])
        guard let tiff = TIFFReader(read: { offset, length in
            guard offset >= 0, length >= 0, offset <= inner.count, length <= inner.count - offset else { return nil }
            return Array(inner[offset..<(offset + length)])
        }, base: 0), let ifd = tiff.ifd(at: tiff.firstIFD), let entry = ifd[0x0005],
              let info = tiff.bytes(of: entry, limit: 4096), info.count >= 5
        else { return nil }
        return Int(info[4])
    }

    /// RAF: FujiIFD → 0xF000 sub-IFD (or the FujiIFD itself) → 0xF00B.
    static func fujiGeometry(_ read: @escaping (Int, Int) -> [UInt8]?) -> Bool? {
        guard let pointer = read(0x64, 8), pointer.count == 8 else { return nil }
        let start = Int(pointer[0]) << 24 | Int(pointer[1]) << 16 | Int(pointer[2]) << 8 | Int(pointer[3])
        guard start > 0, let tiff = TIFFReader(read: read, base: start), let top = tiff.ifd(at: tiff.firstIFD) else { return nil }
        var candidates = [top]
        if let sub = top[0xF000], sub.count == 1, let offset = tiff.integer(sub), let ifd = tiff.ifd(at: offset) { candidates.insert(ifd, at: 0) }
        for ifd in candidates {
            guard let entry = ifd[0xF00B] else { continue }
            guard entry.type == 10 || entry.type == 5, entry.count >= 3, entry.count <= maximumFujiValues, entry.count % 2 == 1,
                  let data = tiff.bytes(of: entry, limit: maximumFujiValues * 8)
            else { return nil }
            let half = (entry.count - 1) / 2
            var nonZero = false
            for index in (1 + half)..<entry.count {
                let numerator = tiff.u32(data, index * 8)
                let denominator = tiff.u32(data, index * 8 + 4)
                if numerator != 0, denominator != 0 { nonZero = true }
            }
            return nonZero
        }
        return nil
    }
}

/// A bounded classic-TIFF reader over untrusted bytes at `base` (offsets in the structure are relative to it).
struct TIFFReader {
    struct Entry {
        let type: Int
        let count: Int
        let field: [UInt8]
    }

    let read: (Int, Int) -> [UInt8]?
    let base: Int
    let little: Bool
    let magic: Int
    let firstIFD: Int

    init?(read: @escaping (Int, Int) -> [UInt8]?, base: Int) {
        guard let header = read(base, 8), header.count == 8 else { return nil }
        switch (header[0], header[1]) {
        case (0x49, 0x49): little = true
        case (0x4D, 0x4D): little = false
        default: return nil
        }
        self.read = read
        self.base = base
        let magic = little ? Int(header[2]) | Int(header[3]) << 8 : Int(header[2]) << 8 | Int(header[3])
        // Classic TIFF (42), ORF (0x4F52 "RO", 0x5352 "RS"), RW2 (0x55).
        guard [42, 0x4F52, 0x5352, 0x0055].contains(magic) else { return nil }
        self.magic = magic
        firstIFD = little
            ? Int(header[4]) | Int(header[5]) << 8 | Int(header[6]) << 16 | Int(header[7]) << 24
            : Int(header[4]) << 24 | Int(header[5]) << 16 | Int(header[6]) << 8 | Int(header[7])
    }

    func u16(_ bytes: [UInt8], _ at: Int) -> Int {
        little ? Int(bytes[at]) | Int(bytes[at + 1]) << 8 : Int(bytes[at]) << 8 | Int(bytes[at + 1])
    }

    func u32(_ bytes: [UInt8], _ at: Int) -> Int {
        little ? Int(bytes[at]) | Int(bytes[at + 1]) << 8 | Int(bytes[at + 2]) << 16 | Int(bytes[at + 3]) << 24
            : Int(bytes[at]) << 24 | Int(bytes[at + 1]) << 16 | Int(bytes[at + 2]) << 8 | Int(bytes[at + 3])
    }

    func ifd(at offset: Int) -> [Int: Entry]? {
        guard offset >= 8, let countBytes = read(base + offset, 2), countBytes.count == 2 else { return nil }
        let count = u16(countBytes, 0)
        guard count > 0, count <= EmbeddedLensTagReader.maximumEntries, let raw = read(base + offset + 2, count * 12), raw.count == count * 12
        else { return nil }
        var entries: [Int: Entry] = [:]
        for index in 0..<count {
            let at = index * 12
            let tag = u16(raw, at)
            if entries[tag] == nil {
                entries[tag] = Entry(type: u16(raw, at + 2), count: u32(raw, at + 4), field: Array(raw[(at + 8)..<(at + 12)]))
            }
        }
        return entries
    }

    /// One SHORT or LONG (or IFD) value of a count-1 entry.
    func integer(_ entry: Entry?) -> Int? {
        guard let entry, entry.count == 1 else { return nil }
        switch entry.type {
        case 3: return u16(entry.field, 0)
        case 4, 13: return u32(entry.field, 0)
        default: return nil
        }
    }

    func subIFDs(of ifd: [Int: Entry]) -> [Int] {
        guard let sub = ifd[330], sub.type == 4 || sub.type == 13, sub.count >= 1, sub.count <= EmbeddedLensTagReader.maximumSubIFDs else { return [] }
        if sub.count == 1 { return [u32(sub.field, 0)] }
        guard let array = read(base + u32(sub.field, 0), sub.count * 4), array.count == sub.count * 4 else { return [] }
        return (0..<sub.count).map { u32(array, $0 * 4) }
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

    /// The value bytes of an entry (inline when ≤ 4 bytes), at most `limit` bytes, else nil.
    func bytes(of entry: Entry, limit: Int) -> [UInt8]? {
        guard let size = Self.typeSize(entry.type), entry.count >= 0, entry.count <= limit / size else { return nil }
        let length = entry.count * size
        if length <= 4 { return Array(entry.field.prefix(length)) }
        let offset = u32(entry.field, 0)
        guard let data = read(base + offset, length), data.count == length else { return nil }
        return data
    }
}
