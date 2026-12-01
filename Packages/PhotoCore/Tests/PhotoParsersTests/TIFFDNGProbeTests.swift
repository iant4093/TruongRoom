import Foundation
import Testing
@testable import PhotoParsers

/// TIFFDNGProbe (orchestrator decision 2026-10-17, batch B1-E R1): a TIFF whose IFD0 carries DNGVersion (50706) is a DNG.
@Suite("TIFFDNGProbe: DNGVersion in IFD0, bounded")
struct TIFFDNGProbeTests {
    /// A classic TIFF with one IFD0 holding `tags` (each a SHORT, count 1), little- or big-endian.
    static func tiff(_ tags: [UInt16], little: Bool = true, ifdOffset: UInt32 = 8, declaredCount: UInt16? = nil) -> [UInt8] {
        func u16(_ v: UInt16) -> [UInt8] { little ? [UInt8(v & 0xFF), UInt8(v >> 8)] : [UInt8(v >> 8), UInt8(v & 0xFF)] }
        func u32(_ v: UInt32) -> [UInt8] {
            let b = [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8(v >> 24)]
            return little ? b : b.reversed()
        }
        var bytes: [UInt8] = (little ? [0x49, 0x49] : [0x4D, 0x4D]) + u16(42) + u32(ifdOffset)
        bytes += [UInt8](repeating: 0, count: Int(ifdOffset) - 8)
        bytes += u16(declaredCount ?? UInt16(tags.count))
        for tag in tags { bytes += u16(tag) + u16(3) + u32(1) + u32(0) }
        bytes += u32(0)
        return bytes
    }

    @Test("DNGVersion in IFD0 is a DNG, in both byte orders and wherever IFD0 sits; a plain TIFF is not")
    func detects() {
        #expect(TIFFDNGProbe.hasDNGVersion(Self.tiff([256, 257, 50706])))
        #expect(TIFFDNGProbe.hasDNGVersion(Self.tiff([50706, 274], little: false)))
        #expect(TIFFDNGProbe.hasDNGVersion(Self.tiff([256, 50706], ifdOffset: 64)))
        #expect(!TIFFDNGProbe.hasDNGVersion(Self.tiff([256, 257, 274])))
    }

    @Test("Malformed, truncated, BigTIFF, JPEG and oversized IFDs are not DNGs, and nothing past IFD0 is read")
    func refuses() {
        var bigTIFF = Self.tiff([50706]); bigTIFF[2] = 43
        #expect(!TIFFDNGProbe.hasDNGVersion(bigTIFF))
        #expect(!TIFFDNGProbe.hasDNGVersion([0xFF, 0xD8, 0xFF, 0xE0, 0, 0x10, 0x4A, 0x46, 0x49, 0x46]), "a JPEG")
        #expect(!TIFFDNGProbe.hasDNGVersion([]))
        #expect(!TIFFDNGProbe.hasDNGVersion(Array(Self.tiff([50706]).prefix(12))), "entries cut off")
        #expect(!TIFFDNGProbe.hasDNGVersion(Self.tiff([50706], declaredCount: 5000)), "more than maximumEntries")
        #expect(!TIFFDNGProbe.hasDNGVersion(Self.tiff([50706], ifdOffset: 8, declaredCount: 0)))
        var outside = Self.tiff([50706]); outside[4] = 0xFF; outside[5] = 0xFF
        #expect(!TIFFDNGProbe.hasDNGVersion(outside), "IFD0 offset past the end")
        // Reads are bounded: the header, the count and exactly count × 12 entry bytes.
        var reads: [(Int, Int)] = []
        let bytes = Self.tiff([256, 50706])
        _ = TIFFDNGProbe.hasDNGVersion { offset, length in
            reads.append((offset, length))
            return Array(bytes[offset..<(offset + length)])
        }
        #expect(reads.map(\.0) == [0, 8, 10] && reads.map(\.1) == [8, 2, 24])
    }

    // MARK: mainImageSize (B1-E follow-up, fix list item 2)

    /// A little-endian classic TIFF built from IFDs of (tag, type, count, 4-byte field) entries; `blobs` are appended at the
    /// returned offsets. IFD0 is the first IFD; the second (if any) is reached only through a SubIFD entry.
    struct Builder {
        var bytes: [UInt8] = [0x49, 0x49, 42, 0, 0, 0, 0, 0]
        static func le32(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)] }
        static func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
        mutating func blob(_ data: [UInt8]) -> Int {
            if bytes.count % 2 == 1 { bytes.append(0) }
            let offset = bytes.count
            bytes += data
            return offset
        }
        mutating func ifd(_ entries: [(tag: Int, type: Int, count: Int, field: [UInt8])]) -> Int {
            var data = Self.le16(entries.count)
            for entry in entries.sorted(by: { $0.tag < $1.tag }) {
                data += Self.le16(entry.tag) + Self.le16(entry.type) + Self.le32(entry.count) + (entry.field + [0, 0, 0, 0]).prefix(4)
            }
            data += Self.le32(0)
            return blob(data)
        }
        mutating func setIFD0(_ offset: Int) { bytes.replaceSubrange(4..<8, with: Self.le32(offset)) }
        static func long(_ tag: Int, _ value: Int) -> (tag: Int, type: Int, count: Int, field: [UInt8]) { (tag, 4, 1, le32(value)) }
        static func short(_ tag: Int, _ value: Int) -> (tag: Int, type: Int, count: Int, field: [UInt8]) { (tag, 3, 1, le16(value)) }
        static let dngVersion: (tag: Int, type: Int, count: Int, field: [UInt8]) = (50706, 1, 4, [1, 4, 0, 0])
    }

    @Test("mainImageSize: IFD0 as the raw image; a raw SubIFD behind a preview IFD0; DefaultCropSize (SHORT, LONG, RATIONAL) first")
    func mainImageSizeLayouts() throws {
        // A flat DNG whose IFD0 is the raw image (NewSubfileType absent = 0), ImageWidth SHORT, ImageLength LONG.
        var flat = Builder()
        flat.setIFD0(flat.ifd([Builder.short(256, 4208), Builder.long(257, 3120), Builder.dngVersion]))
        let size = try #require(TIFFDNGProbe.mainImageSize(flat.bytes))
        #expect(size.width == 4208 && size.height == 3120)
        // Without DNGVersion it is not a DNG: nil.
        var plain = Builder()
        plain.setIFD0(plain.ifd([Builder.short(256, 640), Builder.short(257, 480)]))
        #expect(TIFFDNGProbe.mainImageSize(plain.bytes) == nil)
        // A reduced-resolution IFD0 (NewSubfileType 1) with two SubIFDs: a second preview, then the raw image with a
        // RATIONAL DefaultCropSize (3999.6 → 4000, 3000).
        var layered = Builder()
        let crop = layered.blob(Builder.le32(19998) + Builder.le32(5) + Builder.le32(3000) + Builder.le32(1))
        let preview2 = layered.ifd([Builder.long(254, 1), Builder.long(256, 256), Builder.long(257, 192)])
        let raw = layered.ifd([Builder.long(254, 0), Builder.long(256, 4032), Builder.long(257, 3024), (50720, 5, 2, Builder.le32(crop))])
        let subs = layered.blob(Builder.le32(preview2) + Builder.le32(raw))
        layered.setIFD0(layered.ifd([Builder.long(254, 1), Builder.long(256, 672), Builder.long(257, 504), (330, 4, 2, Builder.le32(subs)),
                                     Builder.dngVersion]))
        let layeredSize = try #require(TIFFDNGProbe.mainImageSize(layered.bytes))
        #expect(layeredSize.width == 4000 && layeredSize.height == 3000)
        // One SubIFD (offset inline); DefaultCropSize as two SHORTs (inline) and as two LONGs (at an offset).
        var short = Builder()
        let rawShort = short.ifd([Builder.long(256, 4000), Builder.long(257, 3000), (50720, 3, 2, Builder.le16(3990) + Builder.le16(2990))])
        short.setIFD0(short.ifd([Builder.long(254, 1), Builder.long(330, rawShort), Builder.dngVersion]))
        #expect(TIFFDNGProbe.mainImageSize(short.bytes).map { [$0.width, $0.height] } == [3990, 2990])
        var long = Builder()
        let pair = long.blob(Builder.le32(5000) + Builder.le32(4000))
        long.setIFD0(long.ifd([Builder.long(256, 5100), Builder.long(257, 4100), (50720, 4, 2, Builder.le32(pair)), Builder.dngVersion]))
        #expect(TIFFDNGProbe.mainImageSize(long.bytes).map { [$0.width, $0.height] } == [5000, 4000])
        // A zero DefaultCropSize falls back to ImageWidth × ImageLength.
        var zero = Builder()
        zero.setIFD0(zero.ifd([Builder.long(256, 800), Builder.long(257, 600), (50720, 3, 2, [0, 0, 0, 0]), Builder.dngVersion]))
        #expect(TIFFDNGProbe.mainImageSize(zero.bytes).map { [$0.width, $0.height] } == [800, 600])
    }

    @Test("mainImageSize refuses malformed DNGs and reads a bounded amount")
    func mainImageSizeRefusesAndIsBounded() {
        // No full-resolution IFD anywhere, a SubIFD offset past the end, too many SubIFDs, missing sizes: nil.
        var previewOnly = Builder()
        let sub = previewOnly.ifd([Builder.long(254, 1), Builder.long(256, 100), Builder.long(257, 100)])
        previewOnly.setIFD0(previewOnly.ifd([Builder.long(254, 1), Builder.long(330, sub), Builder.dngVersion]))
        #expect(TIFFDNGProbe.mainImageSize(previewOnly.bytes) == nil)
        var outside = Builder()
        outside.setIFD0(outside.ifd([Builder.long(254, 1), Builder.long(330, 1 << 30), Builder.dngVersion]))
        #expect(TIFFDNGProbe.mainImageSize(outside.bytes) == nil)
        var tooMany = Builder()
        tooMany.setIFD0(tooMany.ifd([Builder.long(254, 1), (330, 4, TIFFDNGProbe.maximumSubIFDs + 1, Builder.le32(8)), Builder.dngVersion]))
        #expect(TIFFDNGProbe.mainImageSize(tooMany.bytes) == nil)
        var noSize = Builder()
        noSize.setIFD0(noSize.ifd([Builder.short(256, 640), Builder.dngVersion]))
        #expect(TIFFDNGProbe.mainImageSize(noSize.bytes) == nil)
        #expect(TIFFDNGProbe.mainImageSize([]) == nil && TIFFDNGProbe.mainImageSize(Array(noSize.bytes.prefix(12))) == nil)
        // Bounded: header, IFD0 count + entries, the SubIFD offset array, each SubIFD's count + entries, one DefaultCropSize value.
        var layered = Builder()
        let crop = layered.blob(Builder.le32(4000) + Builder.le32(1) + Builder.le32(3000) + Builder.le32(1))
        let raw = layered.ifd([Builder.long(254, 0), Builder.long(256, 4032), Builder.long(257, 3024), (50720, 5, 2, Builder.le32(crop))])
        let subs = layered.blob(Builder.le32(raw) + Builder.le32(raw))
        layered.setIFD0(layered.ifd([Builder.long(254, 1), (330, 4, 2, Builder.le32(subs)), Builder.dngVersion]))
        var reads = 0
        var requested = 0
        let bytes = layered.bytes
        let size = TIFFDNGProbe.mainImageSize { offset, length in
            reads += 1
            requested += length
            guard offset >= 0, length >= 0, offset <= bytes.count, length <= bytes.count - offset else { return nil }
            return Array(bytes[offset..<(offset + length)])
        }
        #expect(size?.width == 4000 && size?.height == 3000)
        #expect(reads == 7 && requested == 8 + 2 + 36 + 8 + 2 + 48 + 16, "\(reads) reads, \(requested) bytes")
    }
}
