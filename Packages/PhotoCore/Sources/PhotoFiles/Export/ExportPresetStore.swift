import Darwin
import Foundation
import PhotoContracts
import PhotoDomain

/// The global export preset folder (S21d; ADR-052 item 3), behind ``ExportPresetStorage``:
///
/// ```text
/// <root>/<uuid>.trexport.json   one preset each (≤ 256 KiB)
/// <root>/.presets.lock          flock(LOCK_EX) around every create, replace and remove
/// <root>/.<name>.<uuid>.tmp     a write in progress (ignored by the listing; swept at the next write)
/// ```
///
/// Durability follows ADR-059: a new file is written to a temporary in the same folder, flushed
/// with `F_FULLFSYNC`, renamed with `RENAME_EXCL` (never over an existing preset) and the folder
/// is flushed. Replacing is `rename(2)` over the old file after the same flush, and only while
/// the current file still hashes to what the caller read (compare-and-swap under the lock), so a
/// file edited elsewhere — or one this build could not read — is never overwritten. A crash at
/// any point leaves the old file or the new one, plus at most a dot-prefixed temporary.
///
/// The only removals are the user's Delete of a preset it read (compare-and-swap) and this
/// store's own temporaries (lines marked `preset-removal-allowlist`).
public final class ExportPresetFiles: ExportPresetStorage, Sendable {
    public static let lockName = ".presets.lock"
    public static let maximumFiles = 2_000
    public static let maximumFileBytes = Int64(ExportPreset.maximumBytes)
    /// `RENAME_EXCL` of `<stdio.h>`.
    static let renameExclusive: UInt32 = 0x0000_0004

    public let folderURL: URL

    public init(folder: URL) {
        folderURL = folder
    }

    /// `Application Support/TruongRoom/Export/Presets` of this (sandboxed) app.
    public static func defaultFolder() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        // Rehearsal: under S21c's one export root (ExportSupportFolder, WatermarkStore.swift).
        return ExportSupportFolder.root(applicationSupport: support, uiTestRun: nil).appending(path: "Presets", directoryHint: .isDirectory)
    }

    public func fileURL(_ fileName: String) -> URL {
        folderURL.appending(path: fileName, directoryHint: .notDirectory)
    }

    // MARK: Listing

    public func list() throws(PhotoError) -> [ExportPresetFileRecord] {
        do {
            guard try lstatIfPresent(folderURL, operation: "stat export preset folder") != nil else { return [] }
            let names = try FileManager.default.contentsOfDirectory(atPath: folderURL.path(percentEncoded: false))
                .filter { ExportPreset.id(fromFileName: $0) != nil }
                .sorted()
            var records: [ExportPresetFileRecord] = []
            for name in names.prefix(Self.maximumFiles) {
                records.append(read(name))
            }
            if names.count > Self.maximumFiles {
                for name in names.dropFirst(Self.maximumFiles) {
                    records.append(ExportPresetFileRecord(fileName: name, bytes: nil, contentHash: nil,
                                                          problem: "more than \(Self.maximumFiles) presets; this one was not read"))
                }
            }
            return records
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "list export presets")
        }
    }

    private func read(_ name: String) -> ExportPresetFileRecord {
        let url = fileURL(name)
        do {
            guard let info = try lstatIfPresent(url, operation: "stat export preset"), info.isRegularFile else {
                return ExportPresetFileRecord(fileName: name, bytes: nil, contentHash: nil, problem: "not a regular file")
            }
            guard info.st_size <= Self.maximumFileBytes else {
                return ExportPresetFileRecord(fileName: name, bytes: nil, contentHash: nil, problem: "larger than 256 KiB")
            }
            let bytes = try PackageArtifactStore.readWhole(url, operation: "read export preset", limit: Self.maximumFileBytes)
            return ExportPresetFileRecord(fileName: name, bytes: bytes, contentHash: StreamingSHA256.digest(of: bytes), problem: nil)
        } catch {
            let typed = POSIXErrorMapping.error(from: error, operation: "read export preset")
            return ExportPresetFileRecord(fileName: name, bytes: nil, contentHash: nil, problem: typed.safeDiagnostic)
        }
    }

    // MARK: Writes

    public func create(fileName: String, bytes: Data) throws(PhotoError) {
        try requireOwnName(fileName)
        try requireSize(bytes)
        do {
            try withLock {
                try writeTemporary(bytes) { temporary in
                    let result = try pathSyscall(temporary, fileURL(fileName)) { from, to in renamex_np(from, to, Self.renameExclusive) }
                    guard result.succeeded else {
                        if result.errorNumber == EEXIST {
                            throw PhotoError(.invalidInput, detail: .targetExists, safeDiagnostic: "an export preset with this file name exists")
                        }
                        throw POSIXErrorMapping.error(errno: result.errorNumber, operation: "create export preset rename")
                    }
                }
                try FileDurability.syncDirectory(folderURL, operation: "flush export preset folder")
            }
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "create export preset")
        }
    }

    public func replace(fileName: String, bytes: Data, expecting: SHA256Digest) throws(PhotoError) {
        try requireOwnName(fileName)
        try requireSize(bytes)
        do {
            try withLock {
                try requireCurrent(fileName, expecting: expecting)
                try writeTemporary(bytes) { temporary in
                    let result = try pathSyscall(temporary, fileURL(fileName)) { from, to in rename(from, to) }
                    guard result.succeeded else {
                        throw POSIXErrorMapping.error(errno: result.errorNumber, operation: "replace export preset rename")
                    }
                }
                try FileDurability.syncDirectory(folderURL, operation: "flush export preset folder")
            }
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "replace export preset")
        }
    }

    public func remove(fileName: String, expecting: SHA256Digest) throws(PhotoError) {
        try requireOwnName(fileName)
        do {
            try withLock {
                try requireCurrent(fileName, expecting: expecting)
                let result = try pathSyscall(fileURL(fileName)) { path in unlink(path) } // preset-removal-allowlist (the user's Delete)
                guard result.succeeded else {
                    throw POSIXErrorMapping.error(errno: result.errorNumber, operation: "remove export preset")
                }
                try FileDurability.syncDirectory(folderURL, operation: "flush export preset folder")
            }
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "remove export preset")
        }
    }

    // MARK: Helpers

    private func requireOwnName(_ fileName: String) throws(PhotoError) {
        guard ExportPreset.id(fromFileName: fileName) != nil else {
            throw PhotoError(.invalidInput, safeDiagnostic: "not an export preset file name")
        }
    }

    private func requireSize(_ bytes: Data) throws(PhotoError) {
        guard !bytes.isEmpty, Int64(bytes.count) <= Self.maximumFileBytes else {
            throw PhotoError(.invalidInput, safeDiagnostic: "an export preset is 1...\(Self.maximumFileBytes) bytes")
        }
    }

    /// The file on disk must still be exactly what the caller read.
    private func requireCurrent(_ fileName: String, expecting: SHA256Digest) throws {
        let record = read(fileName)
        guard let hash = record.contentHash, hash == expecting else {
            throw PhotoError(.staleGeneration, safeDiagnostic: "the preset file changed on disk since it was read; nothing was written")
        }
    }

    /// Writes `bytes` to a new dot-prefixed temporary in the folder, flushes it and hands it to
    /// `commit` (which renames it). On any failure the temporary is removed.
    private func writeTemporary(_ bytes: Data, commit: (URL) throws -> Void) throws {
        let temporary = folderURL.appending(path: ".preset.\(UUID().uuidString.lowercased()).tmp", directoryHint: .notDirectory)
        let opened = try pathSyscall(temporary) { path in open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o644) }
        guard opened.succeeded else {
            throw POSIXErrorMapping.error(errno: opened.errorNumber, operation: "create export preset temporary")
        }
        let fd = opened.value
        var committed = false
        defer {
            if !committed { _ = try? pathSyscall(temporary) { path in unlink(path) } } // preset-removal-allowlist (own temporary)
        }
        do {
            try FileDurability.writeAll(bytes, to: fd, operation: "write export preset")
            try FileDurability.fullSync(fileDescriptor: fd, operation: "flush export preset")
        } catch {
            close(fd)
            throw error
        }
        guard close(fd) == 0 else { throw POSIXErrorMapping.error(errno: errno, operation: "close export preset temporary") }
        try commit(temporary)
        committed = true
    }

    /// Creates the folder (0700) when missing, takes the folder lock, sweeps temporaries left by
    /// an interrupted write, and runs `body`.
    private func withLock(_ body: () throws -> Void) throws {
        if try lstatIfPresent(folderURL, operation: "stat export preset folder") == nil {
            try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileDurability.syncDirectory(folderURL.deletingLastPathComponent(), operation: "flush export preset parent")
        }
        let lockURL = folderURL.appending(path: Self.lockName, directoryHint: .notDirectory)
        let opened = try pathSyscall(lockURL) { path in open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600) }
        guard opened.succeeded else { throw POSIXErrorMapping.error(errno: opened.errorNumber, operation: "open export preset lock") }
        let lock = opened.value
        defer { close(lock) }
        while flock(lock, LOCK_EX) != 0 {
            let code = errno
            if code != EINTR { throw POSIXErrorMapping.error(errno: code, operation: "lock export presets") }
        }
        defer { _ = flock(lock, LOCK_UN) }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folderURL.path(percentEncoded: false))) ?? []
        where name.hasPrefix(".preset.") && name.hasSuffix(".tmp") {
            _ = try? pathSyscall(fileURL(name)) { path in unlink(path) } // preset-removal-allowlist (own temporary)
        }
        try body()
    }
}
