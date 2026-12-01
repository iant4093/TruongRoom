import CryptoKit
import Darwin
import Foundation
import PhotoDomain

/// SHA-256 over bytes or a file descriptor, streamed in bounded chunks (1 MiB).
public enum StreamingSHA256 {
    public static let chunkSize = 1 << 20

    public static func digest(of data: Data) -> PhotoDomain.SHA256Digest {
        makeDigest(SHA256.hash(data: data))
    }

    /// Reads the descriptor from its current offset to end of file.
    public static func digest(readingFrom fd: Int32, operation: String) throws -> (digest: PhotoDomain.SHA256Digest, byteCount: Int64) {
        try digest(readingFrom: fd, operation: operation, isCancelled: { false })
    }

    /// Reads the descriptor to end of file, checking `isCancelled` before every 1 MiB
    /// chunk; a cancellation throws `cancelled` (import cancellation latency is one chunk).
    public static func digest(
        readingFrom fd: Int32, operation: String, isCancelled: () -> Bool
    ) throws -> (digest: PhotoDomain.SHA256Digest, byteCount: Int64) {
        var hasher = SHA256()
        var total: Int64 = 0
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: chunkSize, alignment: 16)
        defer { buffer.deallocate() }
        while true {
            if isCancelled() {
                throw PhotoError(.cancelled, safeDiagnostic: "\(operation) cancelled")
            }
            let count = read(fd, buffer.baseAddress, chunkSize)
            if count < 0 {
                if errno == EINTR { continue }
                throw POSIXErrorMapping.error(errno: errno, operation: "\(operation) read")
            }
            if count == 0 { break }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[0..<count]))
            total += Int64(count)
        }
        return (makeDigest(hasher.finalize()), total)
    }

    static func makeDigest(_ digest: SHA256.Digest) -> PhotoDomain.SHA256Digest {
        // A CryptoKit SHA-256 digest is always 32 bytes, so this cannot fail.
        try! PhotoDomain.SHA256Digest(bytes: Array(digest))
    }
}
