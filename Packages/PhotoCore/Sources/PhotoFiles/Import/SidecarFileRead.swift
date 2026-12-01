import CryptoKit
import Darwin
import Foundation
import PhotoContracts
import PhotoDomain

/// Reads a photo's XMP sidecar once, read-only (S22b; S22 brief section 9 item 2; R2: sidecars are
/// never written). One `open(O_RDONLY | O_CLOEXEC | O_NOFOLLOW)`, `fstat`, at most `maximumBytes + 1`
/// bytes read (a larger file is refused without reading the rest), `fstat` again; size, modification
/// time and inode must agree before and after, and the byte count must equal the size. No write,
/// truncate, rename, `utimes`, extended attribute or lock call is ever made on the path.
extension FileImportAccess: SidecarFileReading {
    public func readSidecar(at url: URL, maximumBytes: Int) throws -> SidecarFileBytes {
        let opened: SyscallResult
        do {
            opened = try pathSyscall(url) { path in open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW) }
        } catch {
            throw SidecarFileReadError(.unreadable)
        }
        guard opened.succeeded else {
            throw SidecarFileReadError(opened.errorNumber == ELOOP ? .notRegularFile : .unreadable)
        }
        let fd = opened.value
        defer { Darwin.close(fd) }
        var before = stat()
        guard fstat(fd, &before) == 0 else { throw SidecarFileReadError(.unreadable) }
        guard before.isRegularFile else { throw SidecarFileReadError(.notRegularFile) }
        guard before.st_size <= off_t(maximumBytes) else { throw SidecarFileReadError(.tooLarge) }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(Int(before.st_size))
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = chunk.withUnsafeMutableBytes { raw in Darwin.read(fd, raw.baseAddress, raw.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw SidecarFileReadError(.unreadable)
            }
            if count == 0 { break }
            bytes.append(contentsOf: chunk[0..<count])
            // Never more than one byte past the limit: a file that grew is refused, not read whole.
            guard bytes.count <= maximumBytes else { throw SidecarFileReadError(.tooLarge) }
        }
        var after = stat()
        guard fstat(fd, &after) == 0 else { throw SidecarFileReadError(.unreadable) }
        guard after.st_size == before.st_size, after.st_ino == before.st_ino,
              Self.nanoseconds(after.st_mtimespec) == Self.nanoseconds(before.st_mtimespec), Int64(bytes.count) == Int64(before.st_size)
        else { throw SidecarFileReadError(.changedDuringRead) }
        return SidecarFileBytes(
            bytes: bytes, sha256: StreamingSHA256.makeDigest(SHA256.hash(data: bytes)), byteLength: Int64(bytes.count),
            modificationNanoseconds: Self.nanoseconds(before.st_mtimespec), inode: UInt64(before.st_ino)
        )
    }
}
