import Foundation
import ZIPFoundation

/// The bounds of a preset pack (document 26 "ZIP and XML ingestion defaults").
public struct SafeZipLimits: Sendable, Hashable {
    public var maximumEntries: Int
    /// Uncompressed bytes of one XMP member.
    public var maximumEntryBytes: Int
    /// Cumulative extracted bytes.
    public var maximumTotalBytes: Int
    /// UTF-8 bytes of one entry path.
    public var maximumPathBytes: Int
    public var chunkBytes: Int
    /// The archive file itself (compressed).
    public var maximumArchiveBytes: Int

    public init(
        maximumEntries: Int = 1_000, maximumEntryBytes: Int = 8 << 20, maximumTotalBytes: Int = 256 << 20, maximumPathBytes: Int = 1_024,
        chunkBytes: Int = 64 << 10, maximumArchiveBytes: Int = 512 << 20
    ) {
        self.maximumEntries = maximumEntries
        self.maximumEntryBytes = maximumEntryBytes
        self.maximumTotalBytes = maximumTotalBytes
        self.maximumPathBytes = maximumPathBytes
        self.chunkBytes = chunkBytes
        self.maximumArchiveBytes = maximumArchiveBytes
    }

    public static let standard = SafeZipLimits()
}

/// Why a pack was refused. Fixed codes and phrases; never an entry name.
public struct ZipRejection: Error, Sendable, Hashable, CustomStringConvertible {
    public enum Code: String, Sendable, Hashable, CaseIterable {
        case unreadableArchive
        case archiveTooLarge
        case zip64
        case inconsistentDirectory
        case tooManyEntries
        case emptyPath
        case pathTooLong
        case absolutePath
        case backslash
        case drivePath
        case nulInPath
        case pathSegment
        case symlink
        case duplicatePath
        case memberTooLarge
        case totalTooLarge
        case noXMPMember
        case sizeExceedsDeclared
        case lengthMismatch
        case checksumMismatch
        case extractionFailed
        case stagingFailed
        case cancelled
    }

    public let code: Code
    /// 1-based position of the entry in the central directory, when one entry caused the refusal.
    public let entry: Int?

    public init(_ code: Code, entry: Int? = nil) {
        self.code = code
        self.entry = entry
    }

    public var reason: String {
        let text: String
        switch code {
        case .unreadableArchive: text = "the file is not a readable ZIP archive (damaged or truncated)"
        case .archiveTooLarge: text = "the archive file is larger than the pack limit"
        case .zip64: text = "ZIP64 and multi-disk archives are not accepted as preset packs"
        case .inconsistentDirectory: text = "the archive's directory is inconsistent"
        case .tooManyEntries: text = "more than 1,000 entries"
        case .emptyPath: text = "an entry has an empty or undecodable path"
        case .pathTooLong: text = "an entry path is longer than 1,024 bytes"
        case .absolutePath: text = "an entry has an absolute path"
        case .backslash: text = "an entry path contains a backslash"
        case .drivePath: text = "an entry path contains a colon (a drive or volume path)"
        case .nulInPath: text = "an entry path contains a NUL character"
        case .pathSegment: text = "an entry path has an empty, '.' or '..' segment"
        case .symlink: text = "an entry is a symbolic link"
        case .duplicatePath: text = "two entries have the same path (after Unicode normalization and case folding)"
        case .memberTooLarge: text = "an XMP member is larger than 8 MiB"
        case .totalTooLarge: text = "the pack expands to more than 256 MiB"
        case .noXMPMember: text = "the pack contains no .xmp file"
        case .sizeExceedsDeclared: text = "an entry expands to more bytes than it declares"
        case .lengthMismatch: text = "an entry's length differs from its declaration"
        case .checksumMismatch: text = "an entry's CRC-32 does not match"
        case .extractionFailed: text = "an entry could not be extracted"
        case .stagingFailed: text = "the staging folder could not be written"
        case .cancelled: text = "cancelled"
        }
        return entry.map { "\(text) (entry \($0))" } ?? text
    }

    public var description: String { "\(code.rawValue): \(reason)" }
}

/// One XMP member extracted into the staging folder.
public struct StagedPackMember: Sendable, Hashable {
    /// The entry's path inside the pack (display only; it never names a file on disk).
    public let path: String
    public let stagedURL: URL
    public let byteLength: Int
}

/// A pack member that was listed and not extracted (ADR-054.1: "the other files are listed").
public struct SkippedPackMember: Sendable, Hashable {
    public let path: String
    public let reason: String
}

public struct StagedPack: Sendable, Hashable {
    public let members: [StagedPackMember]
    public let skipped: [SkippedPackMember]
}

/// Bounded, staged extraction of a ZIP preset pack (document 26; the EXP-003 adversarial cases;
/// the only ZIPFoundation user, document 25).
///
/// **Preflight, before any byte is extracted.** The archive file is at most 512 MiB. Its end
/// record is read independently and must declare at most 1,000 entries, exactly as many as the
/// directory yields, and no ZIP64 or multi-disk layout. Every entry path must be 1…1,024 UTF-8
/// bytes, relative, without NUL, backslash or colon, and without an empty, `.` or `..` segment;
/// no entry may be a symbolic link; no two paths may be equal after Unicode NFC and case folding.
/// Each `.xmp` member declares at most 8 MiB, and together at most 256 MiB. One violation refuses
/// the whole pack.
///
/// **Other files** (ADR-054.1, which supersedes document 26's "reject non-XMP files"): a file
/// whose name does not end in `.xmp`, and macOS archive metadata (`__MACOSX/…`, `._name`,
/// `.DS_Store`), is listed as skipped and never extracted. A pack without any `.xmp` member is
/// refused.
///
/// **Extraction.** Entry paths never become file names: members are written as `0000.xmp`,
/// `0001.xmp` … directly in the caller's staging folder, so no path from an archive can escape
/// it. Bytes are counted as they arrive in 64 KiB chunks; exceeding the declared length, a
/// length that differs at the end, or a CRC-32 that differs from the entry's checksum refuses
/// the pack.
///
/// This function never deletes anything and never exits the process: on a refusal it throws, and
/// the caller, which owns the staging folder, removes it on every path (EXP-003 found a cleanup
/// skipped by `exit()`).
public enum SafeZipIngress {
    public static func extract(
        archiveAt url: URL, into stagingFolder: URL, limits: SafeZipLimits = .standard, isCancelled: () -> Bool = { false }
    ) throws(ZipRejection) -> StagedPack {
        let declaredEntries = try declaredEntryCount(of: url, limits: limits)
        guard declaredEntries <= limits.maximumEntries else { throw ZipRejection(.tooManyEntries) }
        let archive: Archive
        do {
            archive = try Archive(url: url, accessMode: .read)
        } catch {
            throw ZipRejection(.unreadableArchive)
        }

        var members: [(entry: Entry, path: String, position: Int)] = []
        var skipped: [SkippedPackMember] = []
        var keys = Set<String>()
        var declaredTotal: UInt64 = 0
        var position = 0
        for entry in archive {
            position += 1
            guard position <= limits.maximumEntries else { throw ZipRejection(.tooManyEntries, entry: position) }
            let type = entry.type
            let path = entry.path
            try validate(path, isDirectory: type == .directory, position: position, limits: limits)
            guard type != .symlink else { throw ZipRejection(.symlink, entry: position) }
            var key = path.precomposedStringWithCanonicalMapping.lowercased()
            if key.hasSuffix("/") { key.removeLast() }
            guard keys.insert(key).inserted else { throw ZipRejection(.duplicatePath, entry: position) }
            if type == .directory { continue }
            if isArchiveMetadata(path) {
                skipped.append(SkippedPackMember(path: path, reason: "macOS archive metadata"))
                continue
            }
            guard path.lowercased().hasSuffix(".xmp") else {
                skipped.append(SkippedPackMember(path: path, reason: "not an .xmp file"))
                continue
            }
            let size = entry.uncompressedSize
            guard size <= UInt64(limits.maximumEntryBytes) else { throw ZipRejection(.memberTooLarge, entry: position) }
            guard size <= UInt64(limits.maximumTotalBytes) - declaredTotal else { throw ZipRejection(.totalTooLarge, entry: position) }
            declaredTotal += size
            members.append((entry: entry, path: path, position: position))
        }
        guard position == declaredEntries else { throw ZipRejection(.inconsistentDirectory) }
        guard !members.isEmpty else { throw ZipRejection(.noXMPMember) }

        var staged: [StagedPackMember] = []
        var total: UInt64 = 0
        for (index, member) in members.enumerated() {
            if isCancelled() { throw ZipRejection(.cancelled) }
            let name = String(repeating: "0", count: max(0, 4 - String(index).count)) + String(index) + ".xmp"
            let target = stagingFolder.appending(path: name, directoryHint: .notDirectory)
            let handle: FileHandle
            do {
                try Data().write(to: target, options: .withoutOverwriting)
                handle = try FileHandle(forWritingTo: target)
            } catch {
                throw ZipRejection(.stagingFailed, entry: member.position)
            }
            let declared = member.entry.uncompressedSize
            var written: UInt64 = 0
            var rejection: ZipRejection?
            var checksum: CRC32 = 0
            do {
                checksum = try archive.extract(member.entry, bufferSize: limits.chunkBytes, skipCRC32: false) { chunk in
                    if isCancelled() { throw ZipRejection(.cancelled) }
                    let size = UInt64(chunk.count)
                    guard size <= declared - written else { throw ZipRejection(.sizeExceedsDeclared, entry: member.position) }
                    guard size <= UInt64(limits.maximumTotalBytes) - total else { throw ZipRejection(.totalTooLarge, entry: member.position) }
                    written += size
                    total += size
                    do {
                        try handle.write(contentsOf: chunk)
                    } catch {
                        throw ZipRejection(.stagingFailed, entry: member.position)
                    }
                }
            } catch let refused as ZipRejection {
                rejection = refused
            } catch {
                rejection = ZipRejection(.extractionFailed, entry: member.position)
            }
            do {
                try handle.close()
            } catch {
                if rejection == nil { rejection = ZipRejection(.stagingFailed, entry: member.position) }
            }
            if let rejection { throw rejection }
            guard written == declared else { throw ZipRejection(.lengthMismatch, entry: member.position) }
            guard checksum == member.entry.checksum else { throw ZipRejection(.checksumMismatch, entry: member.position) }
            staged.append(StagedPackMember(path: member.path, stagedURL: target, byteLength: Int(written)))
        }
        return StagedPack(members: staged, skipped: skipped)
    }

    // MARK: Path rules

    static func validate(_ path: String, isDirectory: Bool, position: Int, limits: SafeZipLimits) throws(ZipRejection) {
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty else { throw ZipRejection(.emptyPath, entry: position) }
        guard bytes.count <= limits.maximumPathBytes else { throw ZipRejection(.pathTooLong, entry: position) }
        guard !bytes.contains(0) else { throw ZipRejection(.nulInPath, entry: position) }
        guard bytes[0] != UInt8(ascii: "/") else { throw ZipRejection(.absolutePath, entry: position) }
        guard !bytes.contains(UInt8(ascii: "\\")) else { throw ZipRejection(.backslash, entry: position) }
        guard !bytes.contains(UInt8(ascii: ":")) else { throw ZipRejection(.drivePath, entry: position) }
        var segments = path.split(separator: "/", omittingEmptySubsequences: false)
        // A directory entry ends in "/": that one empty last segment is its marker.
        if isDirectory, segments.last == "" { segments.removeLast() }
        guard !segments.isEmpty else { throw ZipRejection(.pathSegment, entry: position) }
        for segment in segments where segment.isEmpty || segment == "." || segment == ".." {
            throw ZipRejection(.pathSegment, entry: position)
        }
    }

    /// `__MACOSX/…`, AppleDouble `._name` and `.DS_Store`: what Finder's Compress adds.
    static func isArchiveMetadata(_ path: String) -> Bool {
        let segments = path.split(separator: "/")
        guard let last = segments.last else { return false }
        return segments.first == "__MACOSX" || last.hasPrefix("._") || last == ".DS_Store"
    }

    // MARK: End record

    /// Reads the end-of-central-directory record independently of the ZIP library: the entry
    /// count the archive declares. The library's iterator stops silently at a damaged directory
    /// entry, so the caller compares what it yields with this number.
    static func declaredEntryCount(of url: URL, limits: SafeZipLimits) throws(ZipRejection) -> Int {
        let tail: [UInt8]
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let size = try handle.seekToEnd()
            guard size <= UInt64(limits.maximumArchiveBytes) else { throw ZipRejection(.archiveTooLarge) }
            // The record is 22 bytes plus a comment of at most 65,535 bytes.
            let length = min(size, 22 + 65_535)
            try handle.seek(toOffset: size - length)
            tail = Array(try handle.read(upToCount: Int(length)) ?? Data())
            guard tail.count == Int(length) else { throw ZipRejection(.unreadableArchive) }
        } catch let refused as ZipRejection {
            throw refused
        } catch {
            throw ZipRejection(.unreadableArchive)
        }
        guard tail.count >= 22 else { throw ZipRejection(.unreadableArchive) }
        func little16(_ offset: Int) -> Int {
            let low = Int(tail[offset])
            let high = Int(tail[offset + 1])
            return low + high * 256
        }
        var index = tail.count - 22
        while index >= 0 {
            if tail[index] == 0x50, tail[index + 1] == 0x4B, tail[index + 2] == 0x05, tail[index + 3] == 0x06,
               index + 22 + little16(index + 20) == tail.count {
                let disk = little16(index + 4)
                let directoryDisk = little16(index + 6)
                let entriesOnDisk = little16(index + 8)
                let entries = little16(index + 10)
                // A directory offset of 0xFFFFFFFF or a count of 0xFFFF marks ZIP64.
                let offsetIsZip64 = little16(index + 16) == 0xFFFF && little16(index + 18) == 0xFFFF
                guard disk == 0, directoryDisk == 0, entriesOnDisk == entries, entries != 0xFFFF, !offsetIsZip64 else {
                    throw ZipRejection(.zip64)
                }
                return entries
            }
            index -= 1
        }
        throw ZipRejection(.unreadableArchive)
    }
}
