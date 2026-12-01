import CZlib

/// zlib-framed DEFLATE with a hard inflation cap (document 30: "DEFLATE uses zlib framing, not
/// raw deflate/gzip; independent checksum …; cap inflation at declared length and reject
/// remaining compressed input/trailing stream data"; S05 brief C5-4).
///
/// Shared by artifact readers and writers. The caller declares the exact decoded length
/// (bounded by ``maximumDecodedLength``) **before** any allocation; the output buffer is never
/// larger than that, so a decompression bomb cannot grow memory.
public enum BoundedZlib {
    /// 256 MiB: far above one 256×256 Float32 tile (256 KiB); a sanity bound, not a budget.
    public static let maximumDecodedLength = 1 << 28

    /// zlib level 6 (document 30). Returns the zlib stream (2-byte header, DEFLATE, Adler-32).
    public static func deflate(_ input: [UInt8], level: Int32 = 6) throws(ParseFailure) -> [UInt8] {
        guard input.count <= maximumDecodedLength else {
            throw ParseFailure(.limitExceeded, "input larger than \(maximumDecodedLength) bytes")
        }
        var capacity = compressBound(uLong(input.count))
        var output = [UInt8](repeating: 0, count: Int(capacity))
        let status = input.withUnsafeBufferPointer { source in
            output.withUnsafeMutableBufferPointer { destination in
                compress2(destination.baseAddress, &capacity, source.baseAddress, uLong(source.count), level)
            }
        }
        guard status == Z_OK else { throw ParseFailure(.malformed, "zlib compression failed (status \(status))") }
        output.removeSubrange(Int(capacity)...)
        return output
    }

    /// Inflates a complete zlib stream that must decode to exactly `decodedLength` bytes and
    /// end exactly at the end of `input`.
    /// - more output than declared → `limitExceeded` (overrun; told apart from a truncated
    ///   stream that exactly fills the buffer by inflating at most one probe byte);
    /// - less output, a truncated stream (including a missing trailer) or bytes after the
    ///   stream end → `malformed`;
    /// - a bad header, DEFLATE data or Adler-32 checksum → `integrity`.
    public static func inflate(_ input: [UInt8], decodedLength: Int) throws(ParseFailure) -> [UInt8] {
        guard decodedLength >= 1, decodedLength <= maximumDecodedLength else {
            throw ParseFailure(.limitExceeded, "declared decoded length \(decodedLength) is outside 1...\(maximumDecodedLength)")
        }
        var output = [UInt8](repeating: 0, count: decodedLength)
        var failure: ParseFailure?
        input.withUnsafeBytes { source in
            output.withUnsafeMutableBytes { destination in
                do {
                    try inflate(source, into: destination)
                } catch {
                    failure = (error as Any) as? ParseFailure ?? ParseFailure(.malformed, "zlib inflate failed")
                }
            }
        }
        if let failure { throw failure }
        return output
    }

    /// Inflates `input` into exactly `output.count` bytes (the caller's buffer, e.g. one tile
    /// scratch buffer reused across tiles). Same rules and errors as ``inflate(_:decodedLength:)``.
    public static func inflate(_ input: UnsafeRawBufferPointer, into output: UnsafeMutableRawBufferPointer) throws(ParseFailure) {
        guard output.count >= 1, output.count <= maximumDecodedLength, let destination = output.baseAddress else {
            throw ParseFailure(.limitExceeded, "declared decoded length \(output.count) is outside 1...\(maximumDecodedLength)")
        }
        guard input.count >= 6, input.count <= Int(UInt32.max), let source = input.baseAddress else {
            throw ParseFailure(.malformed, "a zlib stream is at least 6 bytes")
        }
        var stream = z_stream()
        let initStatus = inflateInit_(&stream, zlibVersion(), Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else { throw ParseFailure(.limitExceeded, "zlib could not start (status \(initStatus))") }
        defer { inflateEnd(&stream) }

        // One call with the whole input and an output buffer of exactly the declared size.
        stream.next_in = UnsafeMutablePointer(mutating: source.assumingMemoryBound(to: Bytef.self))
        stream.avail_in = uInt(input.count)
        stream.next_out = destination.assumingMemoryBound(to: Bytef.self)
        stream.avail_out = uInt(output.count)
        var status = CZlib.inflate(&stream, Z_FINISH)
        if (status == Z_OK || status == Z_BUF_ERROR) && stream.avail_out == 0 {
            // The declared buffer is full but the stream has not ended. One probe byte tells
            // an overrun (more output) from a stream that is truncated or only lacks its
            // trailer; the probe byte is never part of the result.
            var probe: UInt8 = 0
            let probed = withUnsafeMutablePointer(to: &probe) { pointer -> (status: Int32, produced: Bool) in
                stream.next_out = pointer
                stream.avail_out = 1
                let probeStatus = CZlib.inflate(&stream, Z_FINISH)
                let produced = stream.avail_out == 0
                stream.next_out = nil
                stream.avail_out = 0
                return (probeStatus, produced)
            }
            if probed.produced {
                throw ParseFailure(.limitExceeded, "stream decodes to more bytes than declared")
            }
            status = probed.status
        }
        let outcome = (status: status, remainingInput: stream.avail_in, remainingOutput: stream.avail_out)
        switch outcome.status {
        case Z_STREAM_END:
            guard outcome.remainingOutput == 0 else {
                throw ParseFailure(.malformed, "stream decoded to fewer bytes than declared")
            }
            guard outcome.remainingInput == 0 else {
                throw ParseFailure(.malformed, "bytes follow the end of the zlib stream")
            }
        case Z_BUF_ERROR, Z_OK:
            throw ParseFailure(.malformed, "truncated zlib stream")
        case Z_DATA_ERROR, Z_NEED_DICT:
            throw ParseFailure(.integrity, "invalid zlib data or checksum")
        case Z_MEM_ERROR:
            throw ParseFailure(.limitExceeded, "zlib ran out of memory")
        default:
            throw ParseFailure(.malformed, "zlib inflate failed (status \(outcome.status))")
        }
    }
}
