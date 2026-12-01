import Darwin
import Foundation
import PhotoContracts
import PhotoDomain

/// File-system side of import (S03 brief section 2): discovery, read-only source facts,
/// verified Copy transfer. Sources are only ever opened `O_RDONLY | O_NOFOLLOW`; no code
/// here creates, renames, removes or changes anything under a source root.
public struct FileImportAccess: ImportFileAccess {
    public init() {}

    // MARK: Discovery

    public func preflight(
        sourceRoot: URL, destinationRoot: URL?, isCancelled: @escaping @Sendable () -> Bool
    ) throws -> ImportPreflight {
        var counts: [ImportFileClass: Int] = [:]
        var rawBytes: Int64 = 0
        var renderedBytes: Int64 = 0
        var totalBytes: Int64 = 0
        try enumerate(sourceRoot: sourceRoot, chunkSize: 256, isCancelled: isCancelled) { chunk in
            for file in chunk {
                counts[file.fileClass, default: 0] += 1
                totalBytes += file.byteLength
                if file.fileClass == .raw { rawBytes += file.byteLength }
                if file.fileClass == .rendered { renderedBytes += file.byteLength }
            }
        }
        var free: Int64?
        var sameVolume: Bool?
        if let destinationRoot {
            free = Self.freeBytes(at: destinationRoot)
            if let source = try? deviceNumber(of: sourceRoot), let destination = try? deviceNumber(of: destinationRoot) {
                sameVolume = source == destination
            }
        }
        return ImportPreflight(
            countsByClass: counts, rawBytes: rawBytes, totalBytes: totalBytes, destinationFreeBytes: free, sameVolume: sameVolume,
            renderedBytes: renderedBytes
        )
    }

    /// Lazy recursive enumeration with `FileManager.enumerator` (hidden files and package
    /// descendants skipped). Each entry is `lstat`ed for its exact size, nanosecond time and
    /// link status; symbolic links are reported as `symlink` and never followed.
    public func enumerate(
        sourceRoot: URL, chunkSize: Int, isCancelled: @escaping @Sendable () -> Bool,
        deliver: ([DiscoveredFile]) throws -> Void
    ) throws {
        precondition(chunkSize > 0, "chunk size must be positive")
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey]
        let rootPath = sourceRoot.standardizedFileURL.path(percentEncoded: false)
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard let rootInfo = try lstatIfPresent(sourceRoot, operation: "stat import source folder") else {
            throw PhotoError(.sourceUnavailable, safeDiagnostic: "import source folder is missing")
        }
        guard rootInfo.isDirectory else {
            throw PhotoError(.invalidInput, safeDiagnostic: "import source is not a folder")
        }
        guard let enumerator = FileManager.default.enumerator(
            at: sourceRoot.standardizedFileURL, includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { _, _ in true }
        ) else {
            throw PhotoError(.sourceUnavailable, safeDiagnostic: "import source folder cannot be enumerated")
        }
        var chunk: [DiscoveredFile] = []
        chunk.reserveCapacity(chunkSize)
        while let next = enumerator.nextObject() {
            if isCancelled() { throw PhotoError(.cancelled, safeDiagnostic: "import discovery cancelled") }
            guard let url = next as? URL else { continue }
            let path = url.standardizedFileURL.path(percentEncoded: false)
            guard path.hasPrefix(prefix) else { continue }
            let relative = String(path.dropFirst(prefix.count))
            // An entry that vanished or cannot be stat'ed is skipped here; processing
            // re-checks every item against what discovery recorded.
            guard ImportPaths.isSafeRelativePath(relative), let info = try? lstatIfPresent(url, operation: "stat discovered file") else {
                continue
            }
            let isLink = (info.st_mode & S_IFMT) == S_IFLNK
            var isPackage = false
            if info.isDirectory {
                isPackage = (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) ?? false
                // Plain folders are descended into, not reported.
                if !isPackage { continue }
            } else if !isLink && !info.isRegularFile {
                continue // sockets, devices, FIFOs: not files a user imports
            }
            let fileClass = ImportFileClass.classify(fileName: url.lastPathComponent, isSymbolicLink: isLink, isPackage: isPackage)
            let size: Int64 = info.isRegularFile ? Int64(info.st_size) : 0
            chunk.append(DiscoveredFile(
                relativePath: relative, byteLength: size,
                modificationNanoseconds: Self.nanoseconds(info.st_mtimespec), fileClass: fileClass
            ))
            if chunk.count == chunkSize {
                try deliver(chunk)
                chunk.removeAll(keepingCapacity: true)
            }
        }
        if !chunk.isEmpty { try deliver(chunk) }
    }

    /// Free bytes on the volume holding `url`: important-usage capacity, else the plain
    /// available capacity, else `statfs`; nil when none is known. The important-usage key
    /// reads 0 inside the sandbox for some folders (review MUST-FIX 3: the sheet showed
    /// "Zero KB free · not enough space"), so 0 falls through to the next source.
    public static func freeBytes(at url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        var info = statfs()
        let statfsBytes: Int64? = url.withUnsafeFileSystemRepresentation { path in
            guard let path, statfs(path, &info) == 0 else { return nil }
            return Int64(info.f_bavail) * Int64(info.f_bsize)
        }
        return chooseFreeBytes(
            importantUsage: values?.volumeAvailableCapacityForImportantUsage,
            available: values?.volumeAvailableCapacity.map(Int64.init), statfs: statfsBytes
        )
    }

    /// The first positive figure in order. Zero is believed only from `statfs` (the resource
    /// keys can read 0 when unknown); with no figure at all the answer is nil ("unknown").
    public static func chooseFreeBytes(importantUsage: Int64?, available: Int64?, statfs: Int64?) -> Int64? {
        if let positive = [importantUsage, available, statfs].compactMap({ $0 }).first(where: { $0 > 0 }) { return positive }
        return statfs == 0 ? 0 : nil
    }

    static func nanoseconds(_ time: timespec) -> Int64 {
        Int64(time.tv_sec) * 1_000_000_000 + Int64(time.tv_nsec)
    }

    func deviceNumber(of url: URL) throws -> Int32 {
        try withFileSystemPath(url) { path -> Int32 in
            var info = stat()
            guard stat(path, &info) == 0 else {
                throw POSIXErrorMapping.error(errno: errno, operation: "stat volume")
            }
            return info.st_dev
        }
    }
}
