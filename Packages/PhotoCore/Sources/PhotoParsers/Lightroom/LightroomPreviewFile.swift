/// One Lightroom preview level file (S23c; ADR-054.2; lab Q12 mapping §11): in the catalog's
/// `<name> Previews.lrdata`, Lightroom Classic 14/15 store each pyramid level as a separate plain
/// JPEG file (observed on a lab copy of the user's catalog: 1,010 level files, every one starting
/// `FF D8 FF`). These are untrusted bytes from another application, so the whole file is walked
/// with bounds before anything decodes it (ADR-057's rule for the Lightroom side files):
///
/// - size 4 B … 4 MiB (``maximumBytes``); starts with SOI (`FF D8 FF`);
/// - the frame header, through ``RasterImageHeaderReader`` (sides ≤ ``maximumSide``, pixel cap);
/// - every marker segment up to EOI: lengths in range, ≤ 4,096 segments, exactly one frame
///   header, at least one scan, entropy-coded data scanned for the next marker (stuffed `FF 00`
///   and restart markers skipped);
/// - EOI (`FF D9`) is the last marker and ends the file (no trailing bytes: a preview carries
///   nothing after its image);
/// - when the caller knows the level's long side (`PyramidLevel.longDimension`), the frame's long
///   side must equal it (`integrity` otherwise).
///
/// The older `.lrprev` container (an `AgHg` header + JPEG pyramid in one file) is **not** read:
/// it belongs to catalog versions this build does not import (ADR-057 version gate).
public enum LightroomPreviewFile {
    public static let maximumBytes = 4 << 20
    public static let maximumSide = 4096
    public static let maximumSegments = 4096

    public struct Facts: Sendable, Hashable {
        public let width: Int
        public let height: Int
        public let progressive: Bool
        public let hasICCProfile: Bool
        public let components: Int
        public let scans: Int

        public var longEdge: Int { max(width, height) }
        public var encoding: String { progressive ? "jpeg-progressive" : "jpeg-baseline" }
    }

    public static func validate(_ bytes: [UInt8], expectedLongEdge: Int? = nil) throws(ParseFailure) -> Facts {
        guard bytes.count >= 4 else { throw ParseFailure(.malformed, "shorter than a JPEG") }
        guard bytes.count <= maximumBytes else { throw ParseFailure(.limitExceeded, "a Lightroom preview over 4 MiB") }
        guard bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF else { throw ParseFailure(.malformed, "not a JPEG file (no SOI)") }
        let header = try RasterImageHeaderReader.header(bytes, maximumPixels: maximumSide * maximumSide)
        guard header.format == .jpeg else { throw ParseFailure(.malformed, "not a JPEG file") }
        guard header.width <= maximumSide, header.height <= maximumSide else {
            throw ParseFailure(.limitExceeded, "a Lightroom preview side over 4,096 px")
        }

        var offset = 2
        var segments = 0
        var frames = 0
        var scans = 0
        var progressive = false
        var sawEnd = false
        while offset < bytes.count {
            // Fill bytes (`FF FF …`) may precede a marker.
            guard bytes[offset] == 0xFF else { throw ParseFailure(.malformed, "expected a marker", offset: offset) }
            var markerAt = offset
            while markerAt < bytes.count, bytes[markerAt] == 0xFF { markerAt += 1 }
            guard markerAt < bytes.count else { throw ParseFailure(.malformed, "the file ends inside a marker", offset: offset) }
            let marker = bytes[markerAt]
            let segmentStart = markerAt + 1
            segments += 1
            guard segments <= maximumSegments else { throw ParseFailure(.limitExceeded, "more than 4,096 JPEG segments") }
            switch marker {
            case 0xD9:
                guard frames == 1, scans >= 1 else { throw ParseFailure(.malformed, "EOI before a frame and a scan", offset: markerAt) }
                guard segmentStart == bytes.count else { throw ParseFailure(.malformed, "bytes after the end of the image", offset: segmentStart) }
                sawEnd = true
                offset = segmentStart
            case 0xD8:
                throw ParseFailure(.malformed, "a second SOI", offset: markerAt)
            case 0x01, 0xD0...0xD7:
                // Standalone markers outside a scan are tolerated (no length).
                offset = segmentStart
            case 0x00:
                throw ParseFailure(.malformed, "a stuffed zero outside entropy-coded data", offset: markerAt)
            default:
                guard segmentStart + 2 <= bytes.count else { throw ParseFailure(.malformed, "the file ends inside a segment length", offset: markerAt) }
                let length = Int(bytes[segmentStart]) << 8 | Int(bytes[segmentStart + 1])
                guard length >= 2, length <= bytes.count - segmentStart else {
                    throw ParseFailure(.malformed, "a segment runs past the end of the file", offset: markerAt)
                }
                let next = segmentStart + length
                switch marker {
                case 0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF:
                    frames += 1
                    guard frames == 1 else { throw ParseFailure(.malformed, "more than one frame header", offset: markerAt) }
                    guard marker == 0xC0 || marker == 0xC1 || marker == 0xC2 else {
                        throw ParseFailure(.unsupported, "a lossless, hierarchical or arithmetic-coded JPEG", offset: markerAt)
                    }
                    progressive = marker == 0xC2
                    offset = next
                case 0xDA:
                    guard frames == 1 else { throw ParseFailure(.malformed, "a scan before the frame header", offset: markerAt) }
                    guard length >= 8 else { throw ParseFailure(.malformed, "a scan header too short", offset: markerAt) }
                    scans += 1
                    guard scans <= 256 else { throw ParseFailure(.limitExceeded, "more than 256 scans") }
                    offset = try endOfEntropyData(bytes, from: next)
                default:
                    offset = next
                }
            }
            if sawEnd { break }
        }
        guard sawEnd else { throw ParseFailure(.malformed, "the file ends without EOI", offset: bytes.count) }
        if let expectedLongEdge, max(header.width, header.height) != expectedLongEdge {
            throw ParseFailure(.integrity, "the preview's long side differs from its pyramid level")
        }
        return Facts(width: header.width, height: header.height, progressive: progressive, hasICCProfile: header.hasICCProfile,
                     components: header.channels, scans: scans)
    }

    /// The offset of the marker that ends the entropy-coded data starting at `start`: the first
    /// `FF xx` with `xx` neither `00` (a stuffed byte) nor a restart marker `D0…D7`.
    static func endOfEntropyData(_ bytes: [UInt8], from start: Int) throws(ParseFailure) -> Int {
        var index = start
        while index + 1 < bytes.count {
            if bytes[index] == 0xFF {
                let following = bytes[index + 1]
                if following == 0x00 || (0xD0...0xD7).contains(following) || following == 0xFF {
                    index += following == 0xFF ? 1 : 2
                    continue
                }
                return index
            }
            index += 1
        }
        throw ParseFailure(.malformed, "the entropy-coded data runs to the end of the file", offset: start)
    }
}
