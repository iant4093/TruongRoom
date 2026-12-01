import Darwin
import Foundation
import PhotoContracts
import PhotoDomain

/// The files next to a Lightroom catalog that S23c reads (S23 brief section 11; ADR-054.2):
///
///     <catalog folder>/<base> Previews.lrdata/previews.db                     staged (copied) like the catalog
///     <catalog folder>/<base> Previews.lrdata/<U>/<UUUU>/<uuid>-<digest>_<n>  one preview level (plain JPEG)
///     <catalog folder>/<base> Smart Previews.lrdata/<U>/<UUUU>/<uuid>.dng     one Smart Preview (layout unverified)
///
/// Every source file is opened `O_RDONLY | O_NOFOLLOW | O_CLOEXEC`, must be a regular file and is
/// read only up to its bound (a larger file is refused, never cut). Relative paths come from
/// ``LightroomMediaPaths`` (validated components only). Nothing is ever written next to the
/// catalog: the only file created is the staged `previews.db`, by S23a's exclusive-create copy,
/// inside the import's own staging folder. SQLite never opens a source file.
public struct LightroomSideFiles: LightroomMediaFiles {
    static let stagedPreviewsName = "previews.db"
    /// Like the catalog: a `previews.db` larger than this is not staged.
    static let maximumPreviewsDatabaseBytes: Int64 = 2 << 30

    /// Test seam: the bytes reported free on the staging volume (as ``LightroomStaging``'s).
    let freeBytes: (@Sendable (URL) throws -> Int64)?

    public init() {
        freeBytes = nil
    }

    init(freeBytes: (@Sendable (URL) throws -> Int64)?) {
        self.freeBytes = freeBytes
    }

    static func folder(_ catalogFolder: URL, _ name: String?) -> URL? {
        name.map { catalogFolder.appending(path: $0, directoryHint: .isDirectory) }
    }

    // MARK: previews.db

    public func stagePreviewsDatabase(
        catalogFolder: URL, catalogFileName: String, into stagedFolder: URL, isCancelled: @escaping @Sendable () -> Bool
    ) throws -> Result<LightroomStagedPreviews, LightroomPreviewsUnavailable> {
        guard let previews = Self.folder(catalogFolder, LightroomMediaPaths.previewsFolderName(catalogFileName: catalogFileName)) else {
            return .failure(.absent)
        }
        let source = previews.appending(path: Self.stagedPreviewsName, directoryHint: .notDirectory)
        guard let info = try? lstatIfPresent(source, operation: "stat Lightroom previews database") else { return .failure(.absent) }
        guard info.isRegularFile, info.st_size >= 512, Int64(info.st_size) <= Self.maximumPreviewsDatabaseBytes else { return .failure(.unreadable) }
        // A writer may be active: a non-empty write-ahead log or rollback journal means skip.
        for suffix in ["-wal", "-journal"] {
            let sibling = previews.appending(path: Self.stagedPreviewsName + suffix, directoryHint: .notDirectory)
            if let sibling = try? lstatIfPresent(sibling, operation: "stat Lightroom previews sibling"), sibling.st_size > 0 { return .failure(.busy) }
        }
        guard (try? LightroomStaging.requireDatabaseHeader(source)) != nil else { return .failure(.unreadable) }
        // The same margin as the catalog's own copy (pre-build review, batch B1-I): the previews
        // database may be up to 2 GiB and is optional, so it is not staged onto a nearly full volume.
        // Follow-up round 2 (item 4): a refusal for space is its own reason, with what the copy needs, so the import's note
        // can say so (an unreadable free-space figure stays `unreadable`).
        let needed = Int64(info.st_size) + LightroomStaging.freeSpaceMargin
        guard let free = try? (freeBytes?(stagedFolder) ?? LightroomStaging.availableBytes(at: stagedFolder)) else { return .failure(.unreadable) }
        guard free >= needed else { return .failure(.insufficientSpace(neededBytes: needed)) }
        let destination = stagedFolder.appending(path: Self.stagedPreviewsName, directoryHint: .notDirectory)
        let before = try LightroomStaging.hash(source, operation: "hash Lightroom previews database", isCancelled: isCancelled)
        let copied = try LightroomStaging.copyHashing(from: source, to: destination, isCancelled: isCancelled)
        let after = try LightroomStaging.hash(source, operation: "hash Lightroom previews database again", isCancelled: isCancelled)
        let written = try LightroomStaging.hash(destination, operation: "hash staged previews database", isCancelled: isCancelled)
        guard before == copied, copied == after, written == copied else {
            removeOwn(in: stagedFolder)
            return .failure(.unreadable)
        }
        return .success(LightroomStagedPreviews(databaseURL: destination, byteLength: copied.byteLength, sha256: copied.sha256))
    }

    public func removeStagedPreviews(_ staged: LightroomStagedPreviews) {
        guard staged.databaseURL.lastPathComponent == Self.stagedPreviewsName else { return }
        removeOwn(in: staged.databaseURL.deletingLastPathComponent())
    }

    /// Unlinks only the staged previews copy and the siblings SQLite may have made next to it.
    /// `folder` must be a real folder inside a real run folder (never a symbolic link: see
    /// ``LightroomStaging/removeOwnFiles(in:run:)``); otherwise nothing is touched.
    func removeOwn(in folder: URL) {
        guard (try? lstatIfPresent(folder.deletingLastPathComponent(), operation: "stat staging run folder"))?.isDirectory == true,
              (try? lstatIfPresent(folder, operation: "stat staging folder"))?.isDirectory == true
        else { return }
        for name in [Self.stagedPreviewsName, Self.stagedPreviewsName + "-shm", Self.stagedPreviewsName + "-wal"] {
            _ = try? pathSyscall(folder.appending(path: name, directoryHint: .notDirectory)) { path in unlink(path) } // lightroom-staging-removal-allowlist
        }
    }

    // MARK: Preview levels and Smart Previews

    public func readPreviewLevel(catalogFolder: URL, catalogFileName: String, relativePath: String) throws -> Data {
        guard let folder = Self.folder(catalogFolder, LightroomMediaPaths.previewsFolderName(catalogFileName: catalogFileName)),
              Self.isSafe(relativePath)
        else { throw PhotoError(.invalidInput, safeDiagnostic: "a Lightroom preview path is not usable") }
        guard let data = try Self.readBounded(folder.appending(path: relativePath, directoryHint: .notDirectory),
                                              limit: LightroomMediaFormats.maximumPreviewBytes, operation: "read a Lightroom preview")
        else { throw PhotoError(.sourceUnavailable, safeDiagnostic: "a Lightroom preview level file is missing") }
        return data
    }

    public func readSmartPreview(catalogFolder: URL, catalogFileName: String, relativePath: String) throws -> Data? {
        guard let folder = Self.folder(catalogFolder, LightroomMediaPaths.smartPreviewsFolderName(catalogFileName: catalogFileName)),
              Self.isSafe(relativePath)
        else { throw PhotoError(.invalidInput, safeDiagnostic: "a Smart Preview path is not usable") }
        return try Self.readBounded(folder.appending(path: relativePath, directoryHint: .notDirectory),
                                    limit: LightroomMediaFormats.maximumSmartPreviewBytes, operation: "read a Smart Preview")
    }

    public func hasSmartPreviewsFolder(catalogFolder: URL, catalogFileName: String) -> Bool {
        guard let folder = Self.folder(catalogFolder, LightroomMediaPaths.smartPreviewsFolderName(catalogFileName: catalogFileName)) else { return false }
        return (try? lstatIfPresent(folder, operation: "stat Smart Previews folder"))?.isDirectory == true
    }

    /// Three components or fewer, none empty, `.` or `..`, no NUL or backslash (the paths come from
    /// ``LightroomMediaPaths``; this re-checks at the file boundary).
    static func isSafe(_ relativePath: String) -> Bool {
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        return (1...3).contains(parts.count) && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
            && !relativePath.contains("\0") && !relativePath.contains("\\") && !relativePath.hasPrefix("/")
    }

    /// The whole file, or nil when it does not exist. A symbolic link, a non-regular file or a
    /// file over `limit` is refused (`unsupportedFormat`), never followed or cut.
    static func readBounded(_ url: URL, limit: Int, operation: String) throws -> Data? {
        let opened = try pathSyscall(url) { path in open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW) }
        guard opened.succeeded else {
            if opened.errorNumber == ENOENT || opened.errorNumber == ENOTDIR { return nil }
            if opened.errorNumber == ELOOP { throw PhotoError(.unsupportedFormat, safeDiagnostic: "\(operation): a symbolic link") }
            throw POSIXErrorMapping.error(errno: opened.errorNumber, operation: operation)
        }
        let fd = opened.value
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw POSIXErrorMapping.error(errno: errno, operation: operation) }
        guard info.isRegularFile else { throw PhotoError(.unsupportedFormat, safeDiagnostic: "\(operation): not a regular file") }
        guard info.st_size >= 0, info.st_size <= limit else { throw PhotoError(.unsupportedFormat, safeDiagnostic: "\(operation): over \(limit) bytes") }
        let size = Int(info.st_size)
        var data = Data(count: size)
        var done = 0
        try data.withUnsafeMutableBytes { buffer in
            while done < size {
                let count = pread(fd, buffer.baseAddress! + done, size - done, off_t(done))
                if count < 0 {
                    if errno == EINTR { continue }
                    throw POSIXErrorMapping.error(errno: errno, operation: operation)
                }
                if count == 0 { break }
                done += count
            }
        }
        guard done == size else { throw PhotoError(.ioFailure, safeDiagnostic: "\(operation): the file shrank while it was read") }
        return data
    }
}
