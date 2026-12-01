import Darwin
import Foundation
import PhotoContracts
import PhotoDomain

/// The files of the user's imported Adobe LCP lens profiles (S17b; S17 brief section 8; ADR-031
/// item 5, ADR-054 item 4), behind ``ImportedLensProfileFiles``:
///
/// ```text
/// <root>/index.json              replaced atomically: temporary file, F_FULLFSYNC, rename, folder flush
/// <root>/imported/<sha256>.lcp   a copy of the exact imported bytes, written the same way, re-read and verified
/// ```
///
/// `<root>` is `Application Support/TruongRoom/LensProfiles` (``defaultRoot(applicationSupport:uiTestRun:)``).
/// Profiles are local only: never bundled, committed, uploaded or synced. Nothing here interprets
/// the bytes (PhotoParsers does, through PhotoImaging's `LensProfileLibrary`), and no absolute path
/// is ever stored or returned except the URLs the caller passed in.
///
/// Reading the user's choice: a chosen folder is enumerated without following symbolic links
/// (`lstat`), at most 6 levels deep and 1,000 entries in all; only `.lcp` files (any letter case)
/// are candidates and other files in a folder are ignored; a chosen file that is not `.lcp` is
/// refused (`notLCP`); a file larger than 8 MiB is refused (`tooLarge`) before it is read.
public final class ImportedLensProfileStore: ImportedLensProfileFiles, Sendable {
    public static let indexName = "index.json"
    public static let importedFolderName = "imported"
    public static let profileExtension = "lcp"
    public static let maximumProfileBytes: Int64 = 8 << 20
    public static let maximumIndexBytes: Int64 = 4 << 20
    /// Entries visited over the whole choice (files, folders and links).
    public static let maximumEntries = 1_000
    /// A file directly inside a chosen folder is at depth 1.
    public static let maximumDepth = 6

    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// `Application Support/TruongRoom/LensProfiles`, or `…/TruongRoom/uitest-<run>/LensProfiles`
    /// under the UI-test guard (the convention of S21c's `ExportSupportFolder`), so automated runs
    /// never read or change the user's imported profiles.
    public static func defaultRoot(applicationSupport: URL, uiTestRun: String?) -> URL {
        if let run = uiTestRun?.filter({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }), !run.isEmpty {
            return applicationSupport.appending(path: "TruongRoom/uitest-\(run)/LensProfiles", directoryHint: .isDirectory)
        }
        return applicationSupport.appending(path: "TruongRoom/LensProfiles", directoryHint: .isDirectory)
    }

    private var indexURL: URL { root.appending(path: Self.indexName, directoryHint: .notDirectory) }
    private var importedURL: URL { root.appending(path: Self.importedFolderName, directoryHint: .isDirectory) }

    private func profileURL(_ sha256: String) -> URL {
        importedURL.appending(path: sha256 + "." + Self.profileExtension, directoryHint: .notDirectory)
    }

    // MARK: Candidates

    public func candidates(from urls: [URL]) -> (files: [URL], rejected: [(fileName: String, reason: LensProfileImportReport.Rejection)]) {
        candidates(from: urls, limits: .chosen)
    }

    /// ADR-142: the same walk with other bounds (``LensProfileWalkLimits/large`` for Adobe's folders).
    public func candidates(
        from urls: [URL], limits: LensProfileWalkLimits
    ) -> (files: [URL], rejected: [(fileName: String, reason: LensProfileImportReport.Rejection)]) {
        var walk = Walk(limits: limits)
        for url in urls {
            guard !walk.stopped else { break }
            let name = Self.fileName(url)
            guard walk.visit(name) else { break }
            let info: stat?
            do {
                info = try lstatIfPresent(url, operation: "stat chosen lens profile")
            } catch {
                walk.rejected.append((name, .unreadable))
                continue
            }
            guard let info else {
                walk.rejected.append((name, .unreadable))
                continue
            }
            if info.isLensProfileSymlink {
                walk.rejected.append((name, .symlink))
            } else if info.isDirectory {
                enumerate(folder: url, depth: 1, walk: &walk)
            } else if info.isRegularFile, Self.isLCPName(name) {
                if Int64(info.st_size) > Self.maximumProfileBytes {
                    walk.rejected.append((name, .tooLarge))
                } else {
                    walk.files.append(url)
                }
            } else {
                walk.rejected.append((name, .notLCP))
            }
        }
        return (walk.files, walk.rejected)
    }

    private struct Walk {
        let limits: LensProfileWalkLimits
        var files: [URL] = []
        var rejected: [(fileName: String, reason: LensProfileImportReport.Rejection)] = []
        var visited = 0
        var stopped = false

        /// Counts one entry; past the bound records one `tooManyFiles` (with the entry's name) and stops.
        mutating func visit(_ name: String) -> Bool {
            guard !stopped else { return false }
            visited += 1
            if visited > limits.maximumEntries {
                rejected.append((name, .tooManyFiles))
                stopped = true
                return false
            }
            return true
        }
    }

    /// `depth` is the depth of the folder's children (1 for a chosen folder's own files).
    private func enumerate(folder: URL, depth: Int, walk: inout Walk) {
        // At most one name past the remaining bound is read, so a huge folder costs bounded work.
        guard let names = Self.listNames(folder, limit: walk.limits.maximumEntries - walk.visited + 1) else {
            walk.rejected.append((Self.fileName(folder), .unreadable))
            return
        }
        for name in names {
            guard walk.visit(name) else { return }
            let child = folder.appending(path: name, directoryHint: .notDirectory)
            let info: stat?
            do {
                info = try lstatIfPresent(child, operation: "stat lens profile folder entry")
            } catch {
                if Self.isLCPName(name) { walk.rejected.append((name, .unreadable)) }
                continue
            }
            guard let info else { continue }
            if info.isLensProfileSymlink {
                // Never followed, and said so: the link could point at the profiles the user meant.
                walk.rejected.append((name, .symlink))
            } else if info.isDirectory {
                if depth >= walk.limits.maximumDepth {
                    // Its entries would be deeper than allowed: the folder is named once, never read.
                    walk.rejected.append((name, .tooDeep))
                } else {
                    enumerate(folder: folder.appending(path: name, directoryHint: .isDirectory), depth: depth + 1, walk: &walk)
                }
            } else if info.isRegularFile, Self.isLCPName(name) {
                if Int64(info.st_size) > Self.maximumProfileBytes {
                    walk.rejected.append((name, .tooLarge))
                } else {
                    walk.files.append(child)
                }
            }
            // Any other file in a chosen folder is ignored.
        }
    }

    /// Up to `limit` entry names of a folder (not `.` or `..`), sorted; nil when it cannot be opened.
    /// `O_NOFOLLOW`: a folder replaced by a link after its `lstat` is not entered.
    static func listNames(_ folder: URL, limit: Int) -> [String]? {
        guard limit > 0 else { return [] }
        guard let opened = try? pathSyscall(folder, { path in open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }),
              opened.succeeded
        else { return nil }
        guard let directory = fdopendir(opened.value) else {
            close(opened.value)
            return nil
        }
        defer { closedir(directory) }
        var names: [String] = []
        while names.count < limit, let entry = readdir(directory) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                String(decoding: raw.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name == "." || name == ".." || name.isEmpty { continue }
            names.append(name)
        }
        return names.sorted()
    }

    static func isLCPName(_ name: String) -> Bool {
        name.lowercased().hasSuffix("." + profileExtension) && name.utf8.count > profileExtension.utf8.count + 1
    }

    static func fileName(_ url: URL) -> String {
        let name = url.lastPathComponent
        return name.isEmpty ? "(unnamed)" : name
    }

    // MARK: Reading a candidate

    /// The whole file. Errors: a file larger than 8 MiB is `invalidInput` (checked with `lstat`
    /// before anything is read; the importer reports it as `tooLarge`); a link, a non-regular file
    /// or a vanished file is `sourceUnavailable`; other failures map from POSIX.
    public func read(candidate: URL) throws(PhotoError) -> Data {
        do {
            guard let info = try lstatIfPresent(candidate, operation: "stat lens profile"), info.isRegularFile else {
                throw PhotoError(.sourceUnavailable, safeDiagnostic: "the lens profile is missing or not a regular file")
            }
            guard Int64(info.st_size) <= Self.maximumProfileBytes else {
                throw PhotoError(.invalidInput, safeDiagnostic: "the lens profile is larger than 8 MiB")
            }
            return try PackageArtifactStore.readWhole(candidate, operation: "read lens profile", limit: Self.maximumProfileBytes)
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "read lens profile")
        }
    }

    // MARK: Stored copies

    public func store(profile bytes: Data, sha256: String) throws(PhotoError) {
        try Self.checkHash(sha256)
        guard !bytes.isEmpty, Int64(bytes.count) <= Self.maximumProfileBytes else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a lens profile is \(bytes.count) bytes; allowed 1...\(Self.maximumProfileBytes)")
        }
        guard StreamingSHA256.digest(of: bytes).hex == sha256 else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the lens profile bytes do not hash to the given SHA-256")
        }
        do {
            try ensureFolders()
            let destination = profileURL(sha256)
            if let existing = try lstatIfPresent(destination, operation: "stat stored lens profile"), existing.isRegularFile,
               Int64(existing.st_size) == Int64(bytes.count),
               let stored = try? PackageArtifactStore.readWhole(destination, operation: "read stored lens profile", limit: Self.maximumProfileBytes),
               StreamingSHA256.digest(of: stored).hex == sha256 {
                return
            }
            try FileDurability.replaceAtomically(bytes, at: destination, temporaryDirectory: importedURL, operation: "store lens profile")
            // The stored bytes are immutable; an independent re-read proves what is on disk.
            _ = try pathSyscall(destination) { path in chmod(path, 0o444) }
            let reread = try PackageArtifactStore.readWhole(destination, operation: "re-read stored lens profile", limit: Self.maximumProfileBytes)
            guard StreamingSHA256.digest(of: reread).hex == sha256 else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "the stored lens profile differs from the bytes written")
            }
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "store lens profile")
        }
    }

    public func readProfile(sha256: String) throws(PhotoError) -> Data? {
        try Self.checkHash(sha256)
        do {
            let url = profileURL(sha256)
            guard try lstatIfPresent(url, operation: "stat stored lens profile") != nil else { return nil }
            let bytes = try PackageArtifactStore.readWhole(url, operation: "read stored lens profile", limit: Self.maximumProfileBytes)
            guard StreamingSHA256.digest(of: bytes).hex == sha256 else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "a stored lens profile does not hash to its name")
            }
            return bytes
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "read stored lens profile")
        }
    }

    public func removeProfile(sha256: String) throws(PhotoError) {
        try Self.checkHash(sha256)
        do {
            let url = profileURL(sha256)
            guard let info = try lstatIfPresent(url, operation: "stat stored lens profile") else { return }
            guard info.isRegularFile else { throw PhotoError(.integrityFailure, safeDiagnostic: "a stored lens profile is not a regular file") }
            let removed = try pathSyscall(url) { path in unlink(path) }
            guard removed.succeeded || removed.errorNumber == ENOENT else {
                throw POSIXErrorMapping.error(errno: removed.errorNumber, operation: "remove stored lens profile")
            }
            try FileDurability.syncDirectory(importedURL, operation: "remove stored lens profile")
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "remove stored lens profile")
        }
    }

    // MARK: Index

    public func readIndex() throws(PhotoError) -> Data? {
        do {
            guard try lstatIfPresent(indexURL, operation: "stat lens profile index") != nil else { return nil }
            return try PackageArtifactStore.readWhole(indexURL, operation: "read lens profile index", limit: Self.maximumIndexBytes)
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "read lens profile index")
        }
    }

    public func replaceIndex(_ bytes: Data) throws(PhotoError) {
        guard !bytes.isEmpty, Int64(bytes.count) <= Self.maximumIndexBytes else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the lens profile index is \(bytes.count) bytes; allowed 1...\(Self.maximumIndexBytes)")
        }
        do {
            try ensureFolders()
            try FileDurability.replaceAtomically(bytes, at: indexURL, temporaryDirectory: root, operation: "replace lens profile index")
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "replace lens profile index")
        }
    }

    // MARK: Helpers

    /// Only `<64 lowercase hex>` ever names a stored file (no traversal through a hash argument).
    static func checkHash(_ sha256: String) throws(PhotoError) {
        guard sha256.utf8.count == 64, sha256.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a lens profile hash is not 64 lowercase hexadecimal digits")
        }
    }

    /// Creates the folders (0700) when missing and flushes each new entry's parent.
    private func ensureFolders() throws {
        for folder in [root, importedURL] {
            if try lstatIfPresent(folder, operation: "stat lens profile folder") != nil { continue }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileDurability.syncDirectory(folder.deletingLastPathComponent(), operation: "flush lens profile folder")
        }
    }
}

private extension stat {
    var isLensProfileSymlink: Bool { (st_mode & S_IFMT) == S_IFLNK }
}
