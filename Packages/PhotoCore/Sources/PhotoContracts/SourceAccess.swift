import Foundation
import PhotoDomain

/// Security-scoped bookmark bytes plus the access they were created for.
public struct SourceBookmark: Sendable, Hashable, Codable {
    public let data: Data
    /// True when created with read-only security scope (originals).
    public let readOnly: Bool

    public init(data: Data, readOnly: Bool) {
        self.data = data
        self.readOnly = readOnly
    }
}

/// The result of resolving a bookmark. When the bookmark was stale and could be
/// refreshed, `refreshed` holds the new bytes; the caller persists them.
public struct ResolvedSourceBookmark: Sendable {
    public let url: URL
    public let wasStale: Bool
    public let refreshed: SourceBookmark?

    public init(url: URL, wasStale: Bool, refreshed: SourceBookmark?) {
        self.url = url
        self.wasStale = wasStale
        self.refreshed = refreshed
    }
}

/// A balanced security-scoped access grant. Ending it is idempotent; it also ends when
/// the object is deallocated.
public protocol ScopedSourceAccess: AnyObject, Sendable {
    var url: URL { get }
    /// False when the system did not grant scoped access (for example an ordinary,
    /// non-bookmark URL, which needs none).
    var didStartScope: Bool { get }
    func end()
}

/// Facts about a source file read through a read-only handle.
public struct SourceFileFacts: Sendable, Hashable {
    public let byteLength: Int64
    public let modificationDate: Date?
    /// Volume UUID string, when the volume reports one.
    public let volumeUUID: String?
    public let sha256: SHA256Digest

    public init(byteLength: Int64, modificationDate: Date?, volumeUUID: String?, sha256: SHA256Digest) {
        self.byteLength = byteLength
        self.modificationDate = modificationDate
        self.volumeUUID = volumeUUID
        self.sha256 = sha256
    }
}

/// Read-only access to user-selected sources (originals, catalog packages) through
/// security-scoped bookmarks (documents 05/34). There is deliberately no write or
/// open-for-update operation on sources.
public protocol SourceAccess: Sendable {
    func makeBookmark(for url: URL, readOnly: Bool) throws -> SourceBookmark
    func resolve(_ bookmark: SourceBookmark) throws -> ResolvedSourceBookmark
    func beginScopedAccess(to url: URL) -> any ScopedSourceAccess
    /// Opens the file read-only (`O_RDONLY`, no symlink following) and streams SHA-256
    /// in bounded chunks. Never changes the file, its xattrs or its dates.
    func readOnlyFacts(of url: URL) throws -> SourceFileFacts
}
