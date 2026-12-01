import CryptoKit
import Foundation
import PhotoContracts
import PhotoDomain

/// File ▸ Open Recent: app-scope security-scoped bookmarks of recently opened catalog
/// packages, kept in the app's own (sandboxed) user defaults.
///
/// Each entry stores the bookmark, the catalog name, the name of its parent folder for
/// disambiguation and a SHA-256 of the package path for de-duplication. It never stores
/// full paths, and nothing here enumerates folders.
@MainActor
final class RecentCatalogs {
    struct Entry: Codable, Hashable, Identifiable {
        let id: UUID
        var displayName: String
        var folderName: String
        var pathDigest: String
        var bookmark: SourceBookmark

        var menuTitle: String { folderName.isEmpty ? displayName : "\(displayName) — \(folderName)" }
    }

    static let defaultsKey = "TRRecentCatalogs"
    static let maximumCount = 8

    private let defaults: any PreferenceStore
    private let sourceAccess: any SourceAccess

    init(defaults: any PreferenceStore, sourceAccess: any SourceAccess) {
        self.defaults = defaults
        self.sourceAccess = sourceAccess
    }

    var entries: [Entry] {
        guard let data = defaults.data(forKey: Self.defaultsKey),
              let decoded = try? JSONDecoder().decode([Entry].self, from: data)
        else { return [] }
        return decoded
    }

    /// Records (or moves to the top) the catalog at `packageURL`. Needs access to the URL,
    /// which the open/save panel or an active security scope provides.
    func record(packageURL: URL, displayName: String) {
        guard let bookmark = try? sourceAccess.makeBookmark(for: packageURL, readOnly: false) else { return }
        let digest = Self.pathDigest(packageURL)
        var list = entries.filter { $0.pathDigest != digest }
        list.insert(
            Entry(
                id: UUID(), displayName: displayName,
                folderName: packageURL.deletingLastPathComponent().lastPathComponent,
                pathDigest: digest, bookmark: bookmark
            ),
            at: 0
        )
        store(Array(list.prefix(Self.maximumCount)))
    }

    /// Resolves an entry. A stale bookmark is refreshed and the new bytes are stored.
    func resolve(_ entry: Entry) throws -> URL {
        let resolved = try sourceAccess.resolve(entry.bookmark)
        if let refreshed = resolved.refreshed {
            store(entries.map { existing in
                guard existing.id == entry.id else { return existing }
                var updated = existing
                updated.bookmark = refreshed
                updated.pathDigest = Self.pathDigest(resolved.url)
                return updated
            })
        }
        return resolved.url
    }

    func remove(id: UUID) {
        store(entries.filter { $0.id != id })
    }

    /// True when the entry's bookmark no longer resolves (moved to another volume, deleted).
    /// Resolution only: nothing is opened or changed.
    func isMissing(_ entry: Entry) -> Bool {
        (try? sourceAccess.resolve(entry.bookmark)) == nil
    }

    func clear() {
        defaults.removeObject(forKey: Self.defaultsKey)
    }

    static func pathDigest(_ url: URL) -> String {
        let path = url.standardizedFileURL.path(percentEncoded: false)
        return SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func store(_ list: [Entry]) {
        if let data = try? JSONEncoder().encode(list) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }
}
