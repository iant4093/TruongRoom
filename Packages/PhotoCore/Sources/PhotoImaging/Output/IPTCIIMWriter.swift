import CoreGraphics
import Foundation
import ImageIO
import PhotoContracts
import PhotoDomain

/// The IPTC-IIM of a JPEG or TIFF output (batch B1-J; ADR-096 item 3): XMP is authoritative and
/// complete; IIM is best effort within its dataset bounds and its container, the same rule for both
/// formats, and never holds an over-bound or cut entry. When anything is left out of IIM the item's
/// note says so once (``ExportIPTCNote``).
///
/// Measured on macOS 27.0.1 (batch B1-J, `Evidence/2026-10-17-B1J/followup-iptc/`):
///
/// - Both writers store every IPTC dictionary value whole, over its dataset bound too (an 88-byte
///   2:05, a 2,100-byte 2:120): ImageIO neither cuts nor drops. The export's IPTC dictionary holds
///   only values within their bounds (``OutputExtendedMetadata/carryOverIIMBoundsInXMPOnly()``).
/// - Both writers also derive IIM datasets from the XMP object they are handed (`dc:title` → 2:05,
///   `dc:subject` → 2:25, `photoshop:City` → 2:90, …), whole and over their bounds, and an XMP
///   value takes the place of the dictionary's. `kCGImageMetadataShouldExcludeXMP` removes the XMP
///   from the file but not the IIM derived from it. And an XMP object whose only values are
///   `dc:description` and `dc:creator` gets **no** XMP packet in a TIFF (nor in a JPEG): those
///   values went to IIM alone (a 2,000-character caption as an 8,000-byte 2:120). So a JPEG or TIFF
///   whose XMP carries descriptive values gets no XMP object and `kCGImageMetadataShouldExcludeXMP`;
///   its IIM comes from the IPTC dictionary alone (``limiting(_:to:)``), and its XMP is the export's
///   own packet: APP1 segments in a JPEG (``OutputXMP/jpegSegments(_:operations:)``), tag 700 in a
///   TIFF (``setTIFFXMP(_:in:)``; the IIM is tag 33723, type UNDEFINED; no Photoshop tag 34377).
/// - The JPEG writer puts the whole block into one APP13 segment and wraps the segment length at
///   65,536: above ``ExportDescriptiveLimits/maximumJPEGIIMBytes`` (65,478 bytes of IIM) the
///   segment is corrupt, and 1,024 keywords of 64 bytes came back as 75 keywords, the last one cut.
///   The plan's keyword list for a JPEG therefore stops where the block would exceed that bound.
/// - The TIFF writer stored the largest block the export can produce (1,024 keywords of 64 bytes and
///   every field at its bound: 73,103 bytes) whole, and ImageIO read all of it back: within the
///   export's bounds a TIFF has no container limit (the tag's count is 32-bit).
/// - The IPTC dictionary's datasets come out in the dictionary's iteration order, which is not
///   stable between two dictionaries with the same keys: two files with the same values may order
///   their datasets differently (the values are the same).
struct IPTCIIMPlan: Equatable {
    /// One record 2 dataset.
    struct Dataset: Equatable {
        let number: UInt8
        let value: String
    }

    /// The record 2 datasets in the order they are written (2:00 excluded).
    var datasets: [Dataset] = []
    /// The keywords in IIM: a prefix of the list.
    var keywords: [String] = []
    /// The keywords of the list (XMP carries all of them).
    var keywordTotal = 0
    /// The prefix ended at a keyword over 64 bytes (rather than at the container's capacity).
    var keywordTooLong = false
    /// Fields whose value is too long for its dataset: XMP only.
    var omitted: Set<DescriptiveField> = []
    /// The original's country code is longer than 2:100's three bytes (XMP only).
    var countryCodeOmitted = false

    /// The bytes of the IIM block ImageIO writes for the plan's dictionary: 1:90 (UTF-8) and 2:00
    /// (version 2), then 5 header bytes and the value per dataset (measured: equal to the block's
    /// length in every case of the B1-J measurement and of the tests).
    var byteCount: Int {
        ExportDescriptiveLimits.iimEnvelopeBytes + datasets.reduce(0) { $0 + ExportDescriptiveLimits.iimDatasetBytes($1.value.utf8.count) }
    }

    /// The item's line when something was left out of IIM, else nil.
    var note: String? {
        ExportIPTCNote.text(omitted: ExportIPTCNote.names(omitted, countryCode: countryCodeOmitted), keywordsWritten: keywords.count,
                            keywordsTotal: keywordTotal, keywordTooLong: keywordTooLong)
    }
}

enum IPTCIIM {
    /// Record 2 dataset numbers (IIM 4.2).
    static let title: UInt8 = 5, keywords: UInt8 = 25, byline: UInt8 = 80, city: UInt8 = 90, sublocation: UInt8 = 92
    static let state: UInt8 = 95, countryCode: UInt8 = 100, country: UInt8 = 101, copyright: UInt8 = 116, caption: UInt8 = 120

    /// What the IIM of an output holds: every IPTC value of `metadata` within its dataset bound, and
    /// the longest prefix of the keyword list whose keywords fit 64 bytes each and whose block fits
    /// `capacity` (nil: no container bound). Datasets in number order; repeatable ones in list order.
    static func plan(_ metadata: OutputMetadata, capacity: Int?) -> IPTCIIMPlan {
        var plan = IPTCIIMPlan()
        guard let extended = metadata.extended else { return plan }
        let iptc = extended.iptc ?? OutputIPTC()
        let only = extended.xmpOnly ?? OutputIPTC()
        var omitted = Set<DescriptiveField>()
        func add(_ number: UInt8, _ value: String?, _ field: DescriptiveField?, bound: Int) {
            guard let value, !value.isEmpty else { return }
            guard value.utf8.count <= bound else {
                if let field { omitted.insert(field) } else { plan.countryCodeOmitted = true }
                return
            }
            plan.datasets.append(.init(number: number, value: value))
        }
        func bound(_ field: DescriptiveField) -> Int { ExportDescriptiveLimits.maximumIIMBytes(for: field) }
        add(title, iptc.title, .title, bound: bound(.title))
        let keywordIndex = plan.datasets.count
        if iptc.creators.contains(where: { $0.utf8.count > bound(.creator) }) {
            omitted.insert(.creator)                                    // the by-lines move together
        } else {
            for name in iptc.creators { add(byline, name, .creator, bound: bound(.creator)) }
        }
        add(city, iptc.city, .city, bound: bound(.city))
        add(sublocation, iptc.sublocation, .sublocation, bound: bound(.sublocation))
        add(state, iptc.provinceState, .state, bound: bound(.state))
        add(countryCode, iptc.countryCode, nil, bound: ExportDescriptiveLimits.maximumIIMCountryCodeBytes)
        add(country, iptc.country, .country, bound: bound(.country))
        add(copyright, iptc.copyrightNotice, .copyright, bound: bound(.copyright))
        add(caption, iptc.caption, .caption, bound: bound(.caption))
        // What the export carries as XMP only (the catalog's values and the original's alike).
        if only.title != nil { omitted.insert(.title) }
        if !only.creators.isEmpty { omitted.insert(.creator) }
        if only.copyrightNotice != nil { omitted.insert(.copyright) }
        if only.sublocation != nil { omitted.insert(.sublocation) }
        if only.city != nil { omitted.insert(.city) }
        if only.provinceState != nil { omitted.insert(.state) }
        if only.country != nil { omitted.insert(.country) }
        if only.countryCode != nil { plan.countryCodeOmitted = true }
        if extended.xmpDescription != nil { omitted.insert(.caption) }
        // The keywords: the longest prefix within 64 bytes each and within the container.
        let list = iptc.keywords.isEmpty ? only.keywords : iptc.keywords
        var used = plan.byteCount
        var prefix: [String] = []
        for keyword in list {
            guard keyword.utf8.count <= ExportDescriptiveLimits.maximumIIMKeywordBytes else {
                plan.keywordTooLong = true
                break
            }
            let size = ExportDescriptiveLimits.iimDatasetBytes(keyword.utf8.count)
            if let capacity, used + size > capacity { break }
            used += size
            prefix.append(keyword)
        }
        plan.keywords = prefix
        plan.keywordTotal = list.count
        plan.datasets.insert(contentsOf: prefix.map { IPTCIIMPlan.Dataset(number: keywords, value: $0) }, at: keywordIndex)
        plan.omitted = omitted
        return plan
    }

    // MARK: JPEG

    /// The IPTC dictionary `plan` stands for (the keys ``ImageIOEncoding/extendedDictionaries(_:)`` uses).
    static func dictionary(_ plan: IPTCIIMPlan) -> [CFString: Any] {
        let keys: [UInt8: CFString] = [
            title: kCGImagePropertyIPTCObjectName, city: kCGImagePropertyIPTCCity, sublocation: kCGImagePropertyIPTCSubLocation,
            state: kCGImagePropertyIPTCProvinceState, countryCode: kCGImagePropertyIPTCCountryPrimaryLocationCode,
            country: kCGImagePropertyIPTCCountryPrimaryLocationName, copyright: kCGImagePropertyIPTCCopyrightNotice,
            caption: kCGImagePropertyIPTCCaptionAbstract,
        ]
        var dictionary: [CFString: Any] = [:]
        for item in plan.datasets {
            if let key = keys[item.number] { dictionary[key] = item.value }
        }
        let names = plan.datasets.filter { $0.number == byline }.map(\.value)
        if !names.isEmpty { dictionary[kCGImagePropertyIPTCByline] = names }
        if !plan.keywords.isEmpty { dictionary[kCGImagePropertyIPTCKeywords] = plan.keywords }
        return dictionary
    }

    /// A JPEG's or TIFF's destination properties whose IPTC dictionary is exactly `plan`'s: the
    /// dictionary is ImageIO's only IIM source (the file gets no XMP object with descriptive values). The
    /// properties are returned unchanged when they already say the same (every JPEG within the
    /// bounds keeps its bytes); otherwise the keyword list is the plan's prefix and a value over its
    /// bound is gone.
    static func limiting(_ properties: [CFString: Any], to plan: IPTCIIMPlan) -> [CFString: Any] {
        let current = properties[kCGImagePropertyIPTCDictionary] as? [CFString: Any] ?? [:]
        let wanted = dictionary(plan)
        guard !(current as NSDictionary).isEqual(to: wanted as [AnyHashable: Any]) else { return properties }
        var result = properties
        result[kCGImagePropertyIPTCDictionary] = wanted.isEmpty ? nil : wanted
        return result
    }

    // MARK: JPEG check

    static let fieldName = "IPTC-IIM"

    /// The IIM block (8BIM resource 0x0404) of a JPEG header (SOI through the last APPn/COM segment)
    /// as written: its length, or nil when the header has none; a problem when an APP13 segment, the
    /// Photoshop resources or the IIM datasets are malformed or cut (ImageIO's wrapped segment length).
    static func jpegBlock(inHeader header: Data) -> (bytes: Int?, problem: String?) {
        let bytes = [UInt8](header)
        guard bytes.count >= 2, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return (nil, "no JPEG header") }
        let signature = Array("Photoshop 3.0".utf8) + [0]
        var block: [UInt8] = []
        var segments = 0
        var index = 2
        while index + 4 <= bytes.count {
            guard bytes[index] == 0xFF else { return (nil, "a header segment does not start with a marker") }
            let length = Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
            guard length >= 2, index + 2 + length <= bytes.count else { return (nil, "a header segment is cut") }
            let payload = bytes[(index + 4)..<(index + 2 + length)]
            if bytes[index + 1] == 0xED, payload.starts(with: signature) {
                segments += 1
                block += payload.dropFirst(signature.count)
            }
            index += 2 + length
        }
        guard index == bytes.count else { return (nil, "the header ends inside a segment") }
        guard segments > 0 else { return (nil, nil) }
        // The 8BIM resources of the Photoshop block, then the IIM datasets of resource 0x0404.
        var offset = 0
        var found: ArraySlice<UInt8>?
        while offset < block.count {
            guard offset + 12 <= block.count, Array(block[offset..<(offset + 4)]) == Array("8BIM".utf8) else {
                if block[offset...].allSatisfy({ $0 == 0 }) { break }
                return (nil, "the Photoshop resource block is malformed")
            }
            let identifier = Int(block[offset + 4]) << 8 | Int(block[offset + 5])
            offset += 7 + Int(block[offset + 6])
            offset += offset % 2
            guard offset + 4 <= block.count else { return (nil, "a Photoshop resource header is cut") }
            let size = Int(block[offset]) << 24 | Int(block[offset + 1]) << 16 | Int(block[offset + 2]) << 8 | Int(block[offset + 3])
            offset += 4
            guard offset + size <= block.count else { return (nil, "a Photoshop resource is cut") }
            if identifier == 0x0404, found == nil { found = block[offset..<(offset + size)] }
            offset += size + size % 2
        }
        guard let iim = found.map(Array.init) else { return (nil, nil) }
        var position = 0
        while position < iim.count {
            guard position + 5 <= iim.count, iim[position] == 0x1C else { return (iim.count, "an IIM dataset header is malformed") }
            let length = Int(iim[position + 3]) << 8 | Int(iim[position + 4])
            guard length & 0x8000 == 0, position + 5 + length <= iim.count else { return (iim.count, "an IIM dataset is cut") }
            position += 5 + length
        }
        return (iim.count, nil)
    }

    /// Batch B1-J review: the IIM block a JPEG got is exactly the plan's (same length, well formed, one
    /// block or none), or the item fails with "metadata could not be written: IPTC-IIM", never a silently
    /// corrupt APP13. `header` nil: the header could not be scanned.
    static func checkJPEG(header: Data?, plan: IPTCIIMPlan) throws {
        let expected = plan.datasets.isEmpty ? nil : plan.byteCount
        guard let header else {
            if expected != nil { throw OutputMetadata.metadataNotWritten(fieldName) }
            return
        }
        let written = jpegBlock(inHeader: header)
        // ImageIO writes an empty resource 0x0404 into every JPEG it gives an APP13 (measured): no IIM.
        let bytes = written.bytes == 0 ? nil : written.bytes
        guard written.problem == nil, bytes == expected else { throw OutputMetadata.metadataNotWritten(fieldName) }
    }

    // MARK: TIFF

    static let tiffXMPTag = 700

    /// Sets tag 700 (XMP, type BYTE) of the classic TIFF `file` to `packet` (batch B1-J). A tag cannot be
    /// added to an IFD in place, so IFD 0 is written again after the packet at the end of the file with
    /// the new entry in tag order (every other entry unchanged: their values are absolute offsets or
    /// inline, the next-IFD pointer is kept), the header points to it, and the old IFD (and an old tag
    /// 700 value) is zeroed. Reads and writes only the header, the IFD and the new bytes (bounded
    /// memory). Throws "metadata could not be written: XMP packet" for a file this cannot edit (not a
    /// classic TIFF; one that would pass 4 GiB, checked before anything is written).
    static func setTIFFXMP(_ packet: Data, in file: any OutputFileEditing) throws {
        let failure = OutputMetadata.metadataNotWritten(OutputXMP.packetFieldName)
        let length = try file.length
        guard length >= 8, !packet.isEmpty else { throw failure }
        let header = [UInt8](try file.read(at: 0, count: 8))
        let little: Bool
        switch (header[0], header[1]) {
        case (0x49, 0x49): little = true
        case (0x4D, 0x4D): little = false
        default: throw failure
        }
        func value(_ bytes: ArraySlice<UInt8>) -> Int { (little ? bytes.reversed() : Array(bytes)).reduce(0) { $0 << 8 | Int($1) } }
        func encoded(_ value: Int, _ width: Int) -> [UInt8] {
            let bytes = (0..<width).map { UInt8((value >> (8 * $0)) & 0xFF) }
            return little ? bytes : bytes.reversed()
        }
        guard value(header[2..<4]) == 42 else { throw failure }
        let ifd = value(header[4..<8])
        guard ifd >= 8, ifd + 2 <= length else { throw failure }
        let count = value([UInt8](try file.read(at: ifd, count: 2))[0..<2])
        let ifdBytes = 2 + 12 * count + 4
        guard ifd + ifdBytes <= length else { throw failure }
        let table = [UInt8](try file.read(at: ifd + 2, count: 12 * count + 4))
        var entries: [ArraySlice<UInt8>] = (0..<count).map { table[(12 * $0)..<(12 * $0 + 12)] }
        let next = value(table[(12 * count)..<(12 * count + 4)])
        func tag(_ entry: ArraySlice<UInt8>) -> Int { value(entry.prefix(2)) }
        let old = entries.first { tag($0) == tiffXMPTag }
        entries.removeAll { tag($0) == tiffXMPTag }
        // Where everything goes, checked against the 4 GiB bound before the first write.
        let packetOffset = length + length % 2
        let afterPacket = packetOffset + packet.count
        let newIFD = afterPacket + afterPacket % 2
        let end = newIFD + 2 + 12 * (entries.count + 1) + 4
        guard end <= Int(UInt32.max) else { throw failure }
        if let old {
            let oldCount = value(old.dropFirst(4).prefix(4))
            let oldOffset = value(old.dropFirst(8).prefix(4))
            if oldCount > 4, oldOffset + oldCount <= length { try file.write(Data(count: oldCount), at: oldOffset) }
        }
        var tail = Data(count: packetOffset - length)
        tail.append(packet)
        tail.append(Data(count: newIFD - afterPacket))
        var rows = entries.map(Array.init)
        rows.append(encoded(tiffXMPTag, 2) + encoded(1, 2) + encoded(packet.count, 4) + encoded(packetOffset, 4))
        rows.sort { value($0[0..<2]) < value($1[0..<2]) }
        tail.append(contentsOf: encoded(rows.count, 2) + rows.flatMap { $0 } + encoded(next, 4))
        try file.write(tail, at: length)
        try file.write(Data(count: ifdBytes), at: ifd)
        try file.write(Data(encoded(newIFD, 4)), at: 4)
    }
}

/// Random access to an encoded file being finished (batch B1-J: the TIFF's own XMP tag): the
/// in-memory output block of a byte-consumer destination, or the file of a URL destination. A write
/// at the end appends.
protocol OutputFileEditing {
    var length: Int { get throws }
    func read(at offset: Int, count: Int) throws -> Data
    func write(_ data: Data, at offset: Int) throws
}

/// The output block ``ImageIOEncoding/write(_:typeIdentifier:properties:sink:reserveBytes:xmp:finish:)``
/// reserved (appending stays within its reserve when the caller sized it so).
struct MemoryOutputFile: OutputFileEditing {
    let data: NSMutableData

    var length: Int { data.length }

    func read(at offset: Int, count: Int) throws -> Data {
        guard offset >= 0, count >= 0, offset + count <= data.length else { throw OutputMetadata.metadataNotWritten(OutputXMP.packetFieldName) }
        return Data(bytes: data.bytes + offset, count: count)
    }

    func write(_ bytes: Data, at offset: Int) throws {
        guard offset >= 0, offset <= data.length else { throw OutputMetadata.metadataNotWritten(OutputXMP.packetFieldName) }
        if offset + bytes.count > data.length { data.length = offset + bytes.count }
        bytes.withUnsafeBytes { if let base = $0.baseAddress { _ = memcpy(data.mutableBytes + offset, base, bytes.count) } }
    }
}

/// A file on disk, edited through a `FileHandle` (only the bytes read or written are in memory).
struct HandleOutputFile: OutputFileEditing {
    let handle: FileHandle

    var length: Int {
        get throws { Int(try handle.seekToEnd()) }
    }

    func read(at offset: Int, count: Int) throws -> Data {
        try handle.seek(toOffset: UInt64(offset))
        let data = try handle.read(upToCount: count) ?? Data()
        guard data.count == count else { throw OutputMetadata.metadataNotWritten(OutputXMP.packetFieldName) }
        return data
    }

    func write(_ data: Data, at offset: Int) throws {
        try handle.seek(toOffset: UInt64(offset))
        try handle.write(contentsOf: data)
    }
}
