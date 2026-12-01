import CryptoKit
import Darwin
import Foundation
import PhotoContracts
import PhotoDomain

/// Location identity of a file (S03 brief section 3.1): SHA-256 of
/// `volumeUUID ‖ 0x00 ‖ NFC(on-disk path)`. The path comes from `fcntl(F_GETPATH)` on the
/// open descriptor, so it is the path the volume reports (unverified until tested: on a
/// case-insensitive volume, two spellings of one file give one key). No per-file
/// resource identifier is used (S02 brief).
public enum LocationKey {
    public static func make(volumeUUID: String?, onDiskPath: String) -> PhotoDomain.SHA256Digest {
        var hasher = SHA256()
        hasher.update(data: Data((volumeUUID ?? "").utf8))
        hasher.update(data: Data([0]))
        hasher.update(data: Data(onDiskPath.precomposedStringWithCanonicalMapping.utf8))
        return StreamingSHA256.makeDigest(hasher.finalize())
    }

    /// The path of an open descriptor as the file system reports it.
    static func onDiskPath(of fd: Int32) throws -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) + 1)
        let status = buffer.withUnsafeMutableBytes { raw in fcntl(fd, F_GETPATH, raw.baseAddress!) }
        guard status != -1 else {
            throw POSIXErrorMapping.error(errno: errno, operation: "F_GETPATH")
        }
        let length = buffer.firstIndex(of: 0) ?? buffer.count
        return String(decoding: buffer[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

extension FileImportAccess {
    public func readFacts(of url: URL, hashContent: Bool, isCancelled: @escaping @Sendable () -> Bool) throws -> SourceReadFacts {
        let opened = try pathSyscall(url) { path in open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW) }
        guard opened.succeeded else {
            throw POSIXErrorMapping.error(errno: opened.errorNumber, operation: "open import file read-only")
        }
        let fd = opened.value
        defer { close(fd) }
        return try Self.facts(ofOpen: fd, url: url, hashContent: hashContent, isCancelled: isCancelled)
    }

    /// Facts of an already open, read-only descriptor.
    static func facts(ofOpen fd: Int32, url: URL, hashContent: Bool, isCancelled: () -> Bool) throws -> SourceReadFacts {
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw POSIXErrorMapping.error(errno: errno, operation: "stat import file")
        }
        guard info.isRegularFile else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "import file is not a regular file")
        }
        let path = try LocationKey.onDiskPath(of: fd)
        let volume = try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        var contentHash: PhotoDomain.SHA256Digest?
        if hashContent {
            guard lseek(fd, 0, SEEK_SET) == 0 else {
                throw POSIXErrorMapping.error(errno: errno, operation: "rewind import file")
            }
            let hashed = try StreamingSHA256.digest(readingFrom: fd, operation: "hash import file", isCancelled: isCancelled)
            guard hashed.byteCount == Int64(info.st_size) else {
                throw PhotoError(
                    .sourceUnavailable, detail: .changedDuringImport, retryability: .transient,
                    safeDiagnostic: "file changed size while it was hashed"
                )
            }
            contentHash = hashed.digest
        }
        return SourceReadFacts(
            byteLength: Int64(info.st_size), modificationNanoseconds: nanoseconds(info.st_mtimespec),
            volumeUUID: volume, locationKey: LocationKey.make(volumeUUID: volume, onDiskPath: path),
            contentHash: contentHash
        )
    }
}
