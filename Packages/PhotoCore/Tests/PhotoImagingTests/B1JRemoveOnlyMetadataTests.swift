import CoreGraphics
import Foundation
import ImageIO
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// Batch B1-J defect (review finding 7 of the IPTC-limits lane): an "All supported" export whose
/// catalog part only *removes* a field (an explicitly empty value, or a value over its bound) failed
/// with "metadata could not be written: XMP packet". The XMP object built for the catalog's part was
/// left empty, and ImageIO does not serialize an empty object (`CGImageMetadataCreateXMPData` returns
/// nil). PNG, HEIC and AVIF always took that path; JPEG and TIFF took it when the original carried no
/// other XMP value. These tests reproduce the remove-only change through the real encoders and check
/// that every written XMP packet parses and no longer holds the removed field.
@Suite("B1-J: an All supported export whose catalog only removes a field", .serialized)
struct B1JRemoveOnlyMetadataTests {
    static let all = ExportMetadataSettings(policy: .allSupported, keywords: true, ratingLabel: true, excludeLocation: false)
    static let fileTitle = "File title"
    static let fileCaption = "File caption"

    enum Source: String, CaseIterable, Sendable, CustomTestStringConvertible {
        /// Capture fields plus the original's IPTC title, caption and creator.
        case rich
        /// No capture field and only the original's IPTC title: nothing is left after the removal.
        case bare
        var testDescription: String { rawValue }
    }

    enum Removal: String, CaseIterable, Sendable, CustomTestStringConvertible {
        /// The catalog's title is explicitly empty.
        case empty
        /// The catalog's title is over its 1,024-byte bound: not written, and never the original's.
        case tooLong
        var testDescription: String { rawValue }
        var value: String { self == .empty ? "" : String(repeating: "a", count: 1_025) }
    }

    static func original(_ source: Source) -> OutputMetadata {
        var metadata: OutputMetadata
        var extended = OutputExtendedMetadata()
        switch source {
        case .rich:
            metadata = S21aSupport.capture()
            extended.iptc = OutputIPTC(title: fileTitle, caption: fileCaption, creators: ["Test Artist"])
        case .bare:
            metadata = OutputMetadata(software: "TruongRoom test")
            extended.iptc = OutputIPTC(title: fileTitle)
        }
        metadata.extended = extended
        return metadata
    }

    static func removingTitle(_ source: Source, _ removal: Removal) -> OutputMetadata {
        original(source).applying(ExportDescriptive(overrides: [.title: removal.value], keywords: .empty), settings: all)
    }

    /// Every `<x:xmpmeta …>…</x:xmpmeta>` block in the file's bytes (the packets as written).
    static func rawPackets(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        let open = Array("<x:xmpmeta".utf8)
        let close = Array("</x:xmpmeta>".utf8)
        func find(_ needle: [UInt8], from start: Int) -> Int? {
            guard needle.count <= bytes.count else { return nil }
            var index = start
            while index + needle.count <= bytes.count {
                if bytes[index] == needle[0], Array(bytes[index..<(index + needle.count)]) == needle { return index }
                index += 1
            }
            return nil
        }
        var packets: [Data] = []
        var cursor = 0
        while let begin = find(open, from: cursor), let end = find(close, from: begin) {
            packets.append(Data(bytes[begin..<(end + close.count)]))
            cursor = end + close.count
        }
        return packets
    }

    @Test("The builders: a remove-only catalog part sets nothing and builds no XMP object and no packet (never an empty object that fails to serialize); a rating of 0 or an empty label sets nothing either",
          arguments: Removal.allCases)
    func buildersReturnNothingToWrite(_ removal: Removal) throws {
        let bare = Self.removingTitle(.bare, removal)
        #expect(bare.catalogFields == ["Title"], "the catalog's part is recorded: it removed the title")
        #expect(bare.extended?.iptc?.title == nil && bare.extended?.xmpOnly?.title == nil, "the original's title is not carried")
        #expect(try OutputXMP.checkedImageIOAdditions(bare) == nil)
        #expect(try OutputXMP.checkedPacket(bare) == nil)
        #expect(try OutputXMP.tiffPacket(bare) == nil)
        #expect(try OutputXMP.jpegSegments(bare) == nil)
        // A non-empty object that does not serialize still fails with its typed reason.
        var noData = OutputXMP.Operations()
        noData.serialize = { _ in nil }
        var rated = bare
        rated.extended?.rating = 2
        #expect(throws: PhotoError.self) { _ = try OutputXMP.checkedImageIOAdditions(rated, operations: noData) }
        // Rating 0 and an empty label are no value.
        var unrated = bare
        unrated.extended?.rating = 0
        unrated.extended?.label = ""
        #expect(try OutputXMP.checkedImageIOAdditions(unrated) == nil)
        #expect(try OutputXMP.checkedPacket(unrated) == nil)
        // The rich original keeps its caption and creator: the object holds them, without a title.
        let rich = Self.removingTitle(.rich, removal)
        let packet = String(decoding: try #require(try OutputXMP.checkedPacket(rich)), as: UTF8.self)
        #expect(packet.contains(Self.fileCaption) && !packet.contains(Self.fileTitle) && !packet.contains("dc:title"))
    }

    @Test("Through every encoder: the export succeeds, each XMP packet in the file parses, the removed title is in no XMP packet and no IPTC dataset, and the original's other values stay",
          arguments: [ExportFormat.jpeg, .tiff, .png, .heic, .avif], Source.allCases)
    func removeOnlyExports(_ format: ExportFormat, _ source: Source) throws {
        try Self.exportAndCheck(format, source)
    }

    @Test("JPEG XL (when libjxl is linked into this build): the export succeeds and its xml box packet parses without the removed title",
          .enabled(if: LibJXLEncoder.isLinked), arguments: Source.allCases)
    func removeOnlyJPEGXL(_ source: Source) throws {
        try Self.exportAndCheck(.jxl, source)
    }

    static func exportAndCheck(_ format: ExportFormat, _ source: Source) throws {
        for removal in Removal.allCases {
            let metadata = Self.removingTitle(source, removal)
            let settings = ExportSettings(format: format).with(metadata: Self.all)
            let (data, facts) = try S21aSupport.encode(settings, metadata: metadata)
            #expect(!facts.writtenFields.contains("IPTC:Title"), "\(format) \(source) \(removal): \(facts.writtenFields)")
            let packets = Self.rawPackets(data)
            if source == .rich, format != .png, format != .heic, format != .avif {
                // JPEG and TIFF carry the export's own packet, JPEG XL its xml box.
                #expect(!packets.isEmpty, "\(format) \(source) \(removal): no XMP packet in the file")
            }
            for packet in packets {
                let parsed = try #require(CGImageMetadataCreateFromXMPData(packet as CFData), "\(format) \(source) \(removal): an XMP packet does not parse")
                #expect(S21eEncoderMetadataTests.xmpList(parsed, "dc:title").isEmpty, "\(format) \(source) \(removal): dc:title in the packet")
                if source == .rich {
                    #expect(S21eEncoderMetadataTests.xmpList(parsed, "dc:description") == [Self.fileCaption], "\(format) \(removal): caption kept")
                }
                let text = String(decoding: packet, as: UTF8.self)
                #expect(!text.contains(Self.fileTitle) && !text.contains(String(repeating: "a", count: 1_025)))
            }
            if format == .jxl { continue }  // ImageIO is not the JPEG XL reader of these tests
            if let xmp = readBackMetadata(data) {
                #expect(S21eEncoderMetadataTests.xmpList(xmp, "dc:title").isEmpty, "\(format) \(source) \(removal): title read back")
            }
            let iptc = try S21aSupport.properties(data)[kCGImagePropertyIPTCDictionary] as? [CFString: Any]
            #expect(iptc?[kCGImagePropertyIPTCObjectName] == nil, "\(format) \(source) \(removal): IPTC title")
            if source == .rich {
                #expect(iptc?[kCGImagePropertyIPTCCaptionAbstract] as? String == Self.fileCaption, "\(format) \(removal): IPTC caption kept")
            }
        }
    }
}

/// The metadata ImageIO reads back from `data`, or nil.
private func readBackMetadata(_ data: Data) -> CGImageMetadata? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    return CGImageSourceCopyMetadataAtIndex(source, 0, nil)
}
