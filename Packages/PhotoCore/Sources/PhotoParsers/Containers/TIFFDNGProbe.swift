/// Whether a TIFF-structured file is a DNG: its IFD0 carries the DNGVersion tag (50706, DNG 1.6 §6). Orchestrator decision
/// 2026-10-17 (batch B1-E, S19d-1 R1): the type ImageIO reports must not be the only DNG test — a valid DNG whose IFD0 is the
/// raw image itself (a LinearRaw DNG without a preview IFD) is typed `public.tiff` by ImageIO on macOS 27.0.1, and is still a DNG.
///
/// The probe reads untrusted bytes through `read(offset, length)`: the 8-byte header, then IFD0's entry count and entries
/// only (at most `maximumEntries`, so at most 2 + 12 × 4,096 bytes). Anything malformed, truncated or out of bounds is
/// "not a DNG"; nothing is followed beyond IFD0 and no value is decoded.
public enum TIFFDNGProbe {
    public static let dngVersionTag: UInt16 = 50706
    public static let maximumEntries = 4096

    /// `read(offset, length)` returns exactly `length` bytes at `offset`, or nil (end of file, I/O error).
    public static func hasDNGVersion(read: (Int, Int) -> [UInt8]?) -> Bool {
        guard let header = read(0, 8), header.count == 8 else { return false }
        let little: Bool
        switch (header[0], header[1]) {
        case (0x49, 0x49): little = true
        case (0x4D, 0x4D): little = false
        default: return false
        }
        func u16(_ bytes: [UInt8], _ at: Int) -> Int {
            little ? Int(bytes[at]) | Int(bytes[at + 1]) << 8 : Int(bytes[at]) << 8 | Int(bytes[at + 1])
        }
        func u32(_ bytes: [UInt8], _ at: Int) -> Int {
            little ? Int(bytes[at]) | Int(bytes[at + 1]) << 8 | Int(bytes[at + 2]) << 16 | Int(bytes[at + 3]) << 24
                : Int(bytes[at]) << 24 | Int(bytes[at + 1]) << 16 | Int(bytes[at + 2]) << 8 | Int(bytes[at + 3])
        }
        // Classic TIFF only (42); BigTIFF (43) is not a DNG container.
        guard u16(header, 2) == 42 else { return false }
        let ifd0 = u32(header, 4)
        guard ifd0 >= 8, let countBytes = read(ifd0, 2), countBytes.count == 2 else { return false }
        let count = u16(countBytes, 0)
        guard count > 0, count <= maximumEntries, let entries = read(ifd0 + 2, count * 12), entries.count == count * 12 else { return false }
        for index in 0..<count where u16(entries, index * 12) == Int(dngVersionTag) {
            return true
        }
        return false
    }

    /// The maximum number of SubIFDs followed when looking for the main raw image.
    public static let maximumSubIFDs = 16

    /// The declared size of a DNG's main raw image (B1-E follow-up, fix list item 2): for a DNG ImageIO types as a camera RAW but
    /// reports no pixel size (its RAW engine does not decode the file, as measured for several public DNG/GPR files on macOS
    /// 27.0.1), the import takes the size the file declares. The main image is the first IFD with NewSubfileType (254) 0 —
    /// IFD0, else one of IFD0's SubIFDs (330, at most `maximumSubIFDs`) — and its size is DefaultCropSize (50720; SHORT, LONG or
    /// RATIONAL, rounded) when present and positive, else ImageWidth (256) × ImageLength (257). DefaultScale is not applied.
    /// Nil unless IFD0 carries DNGVersion. Every read is bounded (the header, at most 1 + `maximumSubIFDs` IFDs of at most
    /// `maximumEntries` entries, the SubIFD offset array and one 16-byte DefaultCropSize value); anything malformed is nil.
    public static func mainImageSize(read: (Int, Int) -> [UInt8]?) -> (width: Int, height: Int)? {
        guard let header = read(0, 8), header.count == 8 else { return nil }
        let little: Bool
        switch (header[0], header[1]) {
        case (0x49, 0x49): little = true
        case (0x4D, 0x4D): little = false
        default: return nil
        }
        func u16(_ bytes: [UInt8], _ at: Int) -> Int {
            little ? Int(bytes[at]) | Int(bytes[at + 1]) << 8 : Int(bytes[at]) << 8 | Int(bytes[at + 1])
        }
        func u32(_ bytes: [UInt8], _ at: Int) -> Int {
            little ? Int(bytes[at]) | Int(bytes[at + 1]) << 8 | Int(bytes[at + 2]) << 16 | Int(bytes[at + 3]) << 24
                : Int(bytes[at]) << 24 | Int(bytes[at + 1]) << 16 | Int(bytes[at + 2]) << 8 | Int(bytes[at + 3])
        }
        guard u16(header, 2) == 42 else { return nil }
        struct Entry { let type: Int; let count: Int; let field: [UInt8] }
        func ifd(at offset: Int) -> [Int: Entry]? {
            guard offset >= 8, let countBytes = read(offset, 2), countBytes.count == 2 else { return nil }
            let count = u16(countBytes, 0)
            guard count > 0, count <= maximumEntries, let raw = read(offset + 2, count * 12), raw.count == count * 12 else { return nil }
            var entries: [Int: Entry] = [:]
            for index in 0..<count {
                let base = index * 12
                let tag = u16(raw, base)
                if entries[tag] == nil {
                    entries[tag] = Entry(type: u16(raw, base + 2), count: u32(raw, base + 4), field: Array(raw[(base + 8)..<(base + 12)]))
                }
            }
            return entries
        }
        // One integer of a SHORT (3) or LONG (4) field with count 1.
        func integer(_ entry: Entry?) -> Int? {
            guard let entry, entry.count == 1 else { return nil }
            switch entry.type {
            case 3: return u16(entry.field, 0)
            case 4: return u32(entry.field, 0)
            default: return nil
            }
        }
        func size(_ entries: [Int: Entry]) -> (width: Int, height: Int)? {
            if let crop = entries[50720], crop.count == 2 {
                var pair: [Double]?
                switch crop.type {
                case 3: pair = [Double(u16(crop.field, 0)), Double(u16(crop.field, 2))]
                case 4:
                    if let value = read(u32(crop.field, 0), 8), value.count == 8 { pair = [Double(u32(value, 0)), Double(u32(value, 4))] }
                case 5:
                    if let value = read(u32(crop.field, 0), 16), value.count == 16, u32(value, 4) > 0, u32(value, 12) > 0 {
                        pair = [Double(u32(value, 0)) / Double(u32(value, 4)), Double(u32(value, 8)) / Double(u32(value, 12))]
                    }
                default: break
                }
                if let pair, pair[0] >= 1, pair[1] >= 1, pair[0] <= 1_048_576, pair[1] <= 1_048_576 {
                    return (Int(pair[0].rounded()), Int(pair[1].rounded()))
                }
            }
            guard let width = integer(entries[256]), let height = integer(entries[257]), width > 0, height > 0 else { return nil }
            return (width, height)
        }
        guard let ifd0 = ifd(at: u32(header, 4)), ifd0[Int(dngVersionTag)] != nil else { return nil }
        if (integer(ifd0[254]) ?? 0) == 0 { return size(ifd0) }
        guard let sub = ifd0[330], sub.type == 4 || sub.type == 13, sub.count >= 1, sub.count <= maximumSubIFDs else { return nil }
        let offsets: [Int]
        if sub.count == 1 {
            offsets = [u32(sub.field, 0)]
        } else {
            guard let array = read(u32(sub.field, 0), sub.count * 4), array.count == sub.count * 4 else { return nil }
            offsets = (0..<sub.count).map { u32(array, $0 * 4) }
        }
        for offset in offsets {
            guard let entries = ifd(at: offset) else { continue }
            if (integer(entries[254]) ?? 0) == 0 { return size(entries) }
        }
        return nil
    }

    /// `mainImageSize` over bytes already in memory (tests, fuzzing).
    public static func mainImageSize(_ bytes: [UInt8]) -> (width: Int, height: Int)? {
        mainImageSize { offset, length in
            guard offset >= 0, length >= 0, offset <= bytes.count, length <= bytes.count - offset else { return nil }
            return Array(bytes[offset..<(offset + length)])
        }
    }

    /// The same over bytes already in memory (tests, fuzzing).
    public static func hasDNGVersion(_ bytes: [UInt8]) -> Bool {
        hasDNGVersion { offset, length in
            guard offset >= 0, length >= 0, offset <= bytes.count, length <= bytes.count - offset else { return nil }
            return Array(bytes[offset..<(offset + length)])
        }
    }
}
