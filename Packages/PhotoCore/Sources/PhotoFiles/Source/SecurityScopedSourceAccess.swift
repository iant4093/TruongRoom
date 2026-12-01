import Darwin
import Foundation
import os
import PhotoContracts
import PhotoDomain

/// Security-scoped bookmarks and read-only source access (documents 05/34).
///
/// Sources are only ever opened `O_RDONLY | O_NOFOLLOW`; nothing here writes to a source,
/// sets its extended attributes, tags or dates.
public struct SecurityScopedSourceAccess: SourceAccess {
    /// ADR-153 (UI-test runs only; nil in every normal launch): a bookmark that leads outside the allowed
    /// places is refused before any scoped access, also when it is stale, and none is made of one.
    private let locationGuard: CatalogLocationGuard?

    public init(locationGuard: CatalogLocationGuard? = nil) {
        self.locationGuard = locationGuard
    }

    public func makeBookmark(for url: URL, readOnly: Bool) throws -> SourceBookmark {
        try locationGuard?(url)
        var options: URL.BookmarkCreationOptions = [.withSecurityScope]
        if readOnly { options.insert(.securityScopeAllowOnlyReadAccess) }
        do {
            let data = try url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
            return SourceBookmark(data: data, readOnly: readOnly)
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "create bookmark")
        }
    }

    public func resolve(_ bookmark: SourceBookmark) throws -> ResolvedSourceBookmark {
        var stale = false
        let url: URL
        do {
            // ADR-129 item 6(e) (orchestrator 2026-11-08): resolving never mounts a volume (`.withoutMounting`) or shows UI:
            // a bookmark on a volume that is not mounted resolves to "not found" (offline), never to an automount, a network
            // connection or a system dialog. The app uses the network only for user-clicked downloads (ADR-032).
            url = try URL(
                resolvingBookmarkData: bookmark.data, options: [.withSecurityScope, .withoutUI, .withoutMounting],
                relativeTo: nil, bookmarkDataIsStale: &stale
            )
        } catch {
            let mapped = POSIXErrorMapping.error(from: error, operation: "resolve bookmark")
            // A bookmark whose target is gone resolves to "file not found".
            throw PhotoError(
                mapped.code == .ioFailure ? .sourceUnavailable : mapped.code,
                detail: mapped.detail, safeDiagnostic: mapped.safeDiagnostic
            )
        }
        try locationGuard?(url)
        guard stale else {
            return ResolvedSourceBookmark(url: url, wasStale: false, refreshed: nil)
        }
        // Stale: re-create the bookmark while scoped access is active and hand the new
        // bytes back for the caller to persist.
        let scope = beginScopedAccess(to: url)
        defer { scope.end() }
        do {
            let refreshed = try makeBookmark(for: url, readOnly: bookmark.readOnly)
            return ResolvedSourceBookmark(url: url, wasStale: true, refreshed: refreshed)
        } catch {
            throw PhotoError(
                .sourceUnavailable, detail: .staleBookmark,
                safeDiagnostic: "bookmark is stale and could not be refreshed"
            )
        }
    }

    public func beginScopedAccess(to url: URL) -> any ScopedSourceAccess {
        ScopedAccessToken(url: url)
    }

    public func readOnlyFacts(of url: URL) throws -> SourceFileFacts {
        let opened = try pathSyscall(url) { path in open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW) }
        guard opened.succeeded else {
            throw POSIXErrorMapping.error(errno: opened.errorNumber, operation: "open source read-only")
        }
        let fd = opened.value
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw POSIXErrorMapping.error(errno: errno, operation: "stat source")
        }
        guard info.isRegularFile else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "source is not a regular file")
        }
        let hashed = try StreamingSHA256.digest(readingFrom: fd, operation: "hash source")
        guard hashed.byteCount == Int64(info.st_size) else {
            throw PhotoError(
                .ioFailure, retryability: .transient,
                safeDiagnostic: "source changed size while it was hashed"
            )
        }
        let seconds = TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9
        let volume = try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        return SourceFileFacts(
            byteLength: Int64(info.st_size),
            modificationDate: Date(timeIntervalSince1970: seconds),
            volumeUUID: volume,
            sha256: hashed.digest
        )
    }
}

/// Balances `startAccessingSecurityScopedResource` with exactly one `stop…`.
final class ScopedAccessToken: ScopedSourceAccess {
    let url: URL
    let didStartScope: Bool
    private let active: OSAllocatedUnfairLock<Bool>

    init(url: URL) {
        self.url = url
        let started = url.startAccessingSecurityScopedResource()
        self.didStartScope = started
        self.active = OSAllocatedUnfairLock(initialState: started)
    }

    deinit {
        end()
    }

    func end() {
        let shouldStop = active.withLock { value -> Bool in
            defer { value = false }
            return value
        }
        if shouldStop { url.stopAccessingSecurityScopedResource() }
    }
}
