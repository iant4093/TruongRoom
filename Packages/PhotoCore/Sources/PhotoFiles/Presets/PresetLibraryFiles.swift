import Darwin
import Foundation
import PhotoContracts
import PhotoDomain

/// The files of the shared develop-preset library (S22a; ADR-054.1), behind
/// ``PresetLibraryStorage``:
///
/// ```text
/// <root>/library.json          replaced atomically: temporary file, F_FULLFSYNC, rename, folder flush
/// <root>/sources/<sha256>.xmp  the exact imported bytes; written the same way, then re-read and verified
/// <root>/staging/<uuid>/       one import in progress
/// <root>/library.lock          flock(LOCK_EX) around every manifest replace
/// ```
///
/// A manifest replace is a compare-and-swap: under the lock the manifest on disk must still hash
/// to what the caller read, otherwise nothing is written (`staleGeneration`). So a crash at any
/// point leaves either the old or the new manifest, and source files nobody names (swept at the
/// next load). Nothing here interprets the bytes; PhotoInterchange does.
public final class PresetLibraryFiles: PresetLibraryStorage, Sendable {
    public static let manifestName = "library.json"
    public static let sourcesFolderName = "sources"
    public static let stagingFolderName = "staging"
    public static let lockName = "library.lock"
    public static let sourceExtension = "xmp"
    public static let maximumManifestBytes: Int64 = 24 << 20
    public static let maximumSourceBytes: Int64 = 8 << 20

    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    private var manifestURL: URL { root.appending(path: Self.manifestName, directoryHint: .notDirectory) }
    private var sourcesURL: URL { root.appending(path: Self.sourcesFolderName, directoryHint: .isDirectory) }
    private var stagingURL: URL { root.appending(path: Self.stagingFolderName, directoryHint: .isDirectory) }
    private var lockURL: URL { root.appending(path: Self.lockName, directoryHint: .notDirectory) }

    public static func sourceURL(root: URL, hash: SHA256Digest) -> URL {
        root.appending(path: sourcesFolderName, directoryHint: .isDirectory)
            .appending(path: hash.hex + "." + sourceExtension, directoryHint: .notDirectory)
    }

    // MARK: PresetLibraryStorage

    public func readManifest() throws(PhotoError) -> Data? {
        do {
            guard try lstatIfPresent(manifestURL, operation: "stat preset library manifest") != nil else { return nil }
            return try PackageArtifactStore.readWhole(manifestURL, operation: "read preset library manifest", limit: Self.maximumManifestBytes)
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "read preset library manifest")
        }
    }

    public func replaceManifest(_ bytes: Data, expecting previous: SHA256Digest?) throws(PhotoError) {
        guard !bytes.isEmpty, Int64(bytes.count) <= Self.maximumManifestBytes else {
            throw PhotoError(.invalidInput, safeDiagnostic: "preset library manifest is \(bytes.count) bytes; allowed 1...\(Self.maximumManifestBytes)")
        }
        do {
            try ensureFolders()
            let opened = try pathSyscall(lockURL) { path in open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600) }
            guard opened.succeeded else {
                throw POSIXErrorMapping.error(errno: opened.errorNumber, operation: "open preset library lock")
            }
            let lock = opened.value
            defer { close(lock) }
            while flock(lock, LOCK_EX) != 0 {
                let code = errno
                if code != EINTR { throw POSIXErrorMapping.error(errno: code, operation: "lock preset library") }
            }
            defer { _ = flock(lock, LOCK_UN) }
            let current = try readManifest().map { StreamingSHA256.digest(of: $0) }
            guard current == previous else {
                throw PhotoError(.staleGeneration, safeDiagnostic: "the preset library changed on disk since it was read")
            }
            try FileDurability.replaceAtomically(bytes, at: manifestURL, temporaryDirectory: root, operation: "replace preset library manifest")
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "replace preset library manifest")
        }
    }

    public func writeSource(_ bytes: Data, hash: SHA256Digest) throws(PhotoError) {
        guard !bytes.isEmpty, Int64(bytes.count) <= Self.maximumSourceBytes else {
            throw PhotoError(.invalidInput, safeDiagnostic: "preset source is \(bytes.count) bytes; allowed 1...\(Self.maximumSourceBytes)")
        }
        guard StreamingSHA256.digest(of: bytes) == hash else {
            throw PhotoError(.invalidInput, safeDiagnostic: "preset source bytes do not hash to the given SHA-256")
        }
        do {
            try ensureFolders()
            let destination = Self.sourceURL(root: root, hash: hash)
            if let existing = try lstatIfPresent(destination, operation: "stat preset source"), existing.isRegularFile,
               existing.st_size == Int64(bytes.count),
               let stored = try? PackageArtifactStore.readWhole(destination, operation: "read preset source", limit: Self.maximumSourceBytes),
               StreamingSHA256.digest(of: stored) == hash {
                return
            }
            try FileDurability.replaceAtomically(bytes, at: destination, temporaryDirectory: sourcesURL, operation: "write preset source")
            // The stored bytes are immutable; an independent re-read proves what is on disk.
            _ = try pathSyscall(destination) { path in chmod(path, 0o444) }
            let reread = try PackageArtifactStore.readWhole(destination, operation: "re-read preset source", limit: Self.maximumSourceBytes)
            guard StreamingSHA256.digest(of: reread) == hash else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "preset source re-read differs from the bytes written")
            }
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "write preset source")
        }
    }

    public func readSource(_ hash: SHA256Digest) throws(PhotoError) -> Data {
        do {
            let bytes = try PackageArtifactStore.readWhole(
                Self.sourceURL(root: root, hash: hash), operation: "read preset source", limit: Self.maximumSourceBytes
            )
            guard StreamingSHA256.digest(of: bytes) == hash else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "stored preset source does not hash to its name")
            }
            return bytes
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "read preset source")
        }
    }

    public func makeStagingFolder() throws(PhotoError) -> URL {
        do {
            try ensureFolders()
            let folder = stagingURL.appending(path: UUID().uuidString.lowercased(), directoryHint: .isDirectory)
            let made = try pathSyscall(folder) { path in mkdir(path, 0o700) }
            guard made.succeeded else {
                throw POSIXErrorMapping.error(errno: made.errorNumber, operation: "create preset staging folder")
            }
            return folder
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "create preset staging folder")
        }
    }

    public func removeStagingFolder(_ folder: URL) throws(PhotoError) {
        // Only a folder this storage made: a UUID-named child of staging/.
        guard folder.deletingLastPathComponent().standardizedFileURL.path(percentEncoded: false)
                == stagingURL.standardizedFileURL.path(percentEncoded: false),
              UUID(uuidString: folder.lastPathComponent) != nil
        else {
            throw PhotoError(.invalidInput, safeDiagnostic: "not a preset staging folder")
        }
        do {
            guard try lstatIfPresent(folder, operation: "stat preset staging folder") != nil else { return }
            try FileManager.default.removeItem(at: folder)
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "remove preset staging folder")
        }
    }

    public func sweep(referenced: Set<SHA256Digest>) throws(PhotoError) -> PresetLibrarySweep {
        do {
            guard try lstatIfPresent(root, operation: "stat preset library") != nil else {
                return PresetLibrarySweep(removedSources: 0, removedStagingFolders: 0)
            }
            let manager = FileManager.default
            var removedStaging = 0
            if try lstatIfPresent(stagingURL, operation: "stat preset staging") != nil {
                for name in try manager.contentsOfDirectory(atPath: stagingURL.path(percentEncoded: false)) {
                    try manager.removeItem(at: stagingURL.appending(path: name))
                    removedStaging += 1
                }
            }
            var removedSources = 0
            if try lstatIfPresent(sourcesURL, operation: "stat preset sources") != nil {
                let keep = Set(referenced.map { $0.hex + "." + Self.sourceExtension })
                for name in try manager.contentsOfDirectory(atPath: sourcesURL.path(percentEncoded: false)) where !keep.contains(name) {
                    // Only our own names: `<64 hex>.xmp`, and the temporaries of an interrupted write.
                    let stem = name.hasSuffix("." + Self.sourceExtension) ? String(name.dropLast(Self.sourceExtension.count + 1)) : ""
                    let isSource = (try? SHA256Digest(hex: stem)) != nil
                    let isTemporary = name.hasPrefix(".") && name.hasSuffix(".tmp")
                    guard isSource || isTemporary else { continue }
                    try manager.removeItem(at: sourcesURL.appending(path: name))
                    if isSource { removedSources += 1 }
                }
            }
            for name in try manager.contentsOfDirectory(atPath: root.path(percentEncoded: false))
            where name.hasPrefix("." + Self.manifestName + ".") && name.hasSuffix(".tmp") {
                try manager.removeItem(at: root.appending(path: name))
            }
            return PresetLibrarySweep(removedSources: removedSources, removedStagingFolders: removedStaging)
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "sweep preset library")
        }
    }

    // MARK: Folders

    /// Creates the library folders (0700) when missing and flushes each new entry's parent.
    private func ensureFolders() throws {
        for folder in [root, sourcesURL, stagingURL] {
            if try lstatIfPresent(folder, operation: "stat preset library folder") != nil { continue }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileDurability.syncDirectory(folder.deletingLastPathComponent(), operation: "flush preset library folder")
        }
    }
}
