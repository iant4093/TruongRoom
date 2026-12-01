/// The length-prefixed zlib framing Lightroom Classic uses for some catalog columns (S23a;
/// document 05: "History steps (4-byte big-endian length + zlib)"; Q12 parser specification
/// sections 1 and 5): a 4-byte **big-endian** decoded length, then one zlib stream.
///
/// Observed on `Adobe_libraryImageDevelopHistoryStep.text` (a Lua table) and
/// `Adobe_AdditionalMetadata.xmp` (an XMP packet); accepted on snapshots. The decoded bytes are
/// handed to the Lua-table parser or to the XMP reader; this type only removes the framing.
///
/// The declared length is checked against the cap **before** any allocation, the output buffer
/// is exactly that long, and the stream must end exactly at the end of the input
/// (``BoundedZlib/inflate(_:decodedLength:)``), so an inflation bomb cannot grow memory.
public enum LightroomBlob {
    /// 8 MiB: the Lua-table input bound (document 05).
    public static let maximumLuaLength = 8 << 20
    /// The framing header: the declared decoded length.
    public static let headerLength = 4

    /// Removes the framing.
    /// - `malformed`: shorter than a header plus the smallest zlib stream, fewer decoded bytes
    ///   than declared, a truncated stream, or bytes after the stream end;
    /// - `limitExceeded`: a declared length outside `1...maximumDecodedLength`, or a stream that
    ///   decodes to more than it declares;
    /// - `integrity`: a bad zlib header, DEFLATE data or Adler-32 checksum.
    public static func inflate(_ bytes: [UInt8], maximumDecodedLength: Int = maximumLuaLength) throws(ParseFailure) -> [UInt8] {
        guard bytes.count >= headerLength + 6 else {
            throw ParseFailure(.malformed, "shorter than a length prefix and a zlib stream", offset: 0)
        }
        let declared = Int(bytes[0]) << 24 | Int(bytes[1]) << 16 | Int(bytes[2]) << 8 | Int(bytes[3])
        guard declared >= 1, declared <= maximumDecodedLength, declared <= BoundedZlib.maximumDecodedLength else {
            throw ParseFailure(.limitExceeded, "declared length \(declared) is outside 1...\(maximumDecodedLength)", offset: 0)
        }
        return try BoundedZlib.inflate(Array(bytes[headerLength...]), decodedLength: declared)
    }

    /// Adds the framing (zlib level 6). Used by tests and fixtures; the app never writes
    /// Lightroom data.
    public static func deflate(_ decoded: [UInt8]) throws(ParseFailure) -> [UInt8] {
        guard !decoded.isEmpty, decoded.count <= Int(UInt32.max) else {
            throw ParseFailure(.limitExceeded, "decoded length \(decoded.count) is outside 1...\(UInt32.max)")
        }
        let length = UInt32(decoded.count)
        let header = [UInt8(length >> 24), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)]
        return header + (try BoundedZlib.deflate(decoded))
    }
}
