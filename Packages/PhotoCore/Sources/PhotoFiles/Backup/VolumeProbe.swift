import Darwin
import Foundation
import PhotoContracts
import PhotoDomain

/// The destination write probe (S05b review F1; user decision "Support exFAT too"): what a backup
/// volume can do is measured, never inferred from its format name. The probe works in a new
/// hidden folder `.TruongRoom-probe-<uuid>` inside the given folder and removes it (and the
/// AppleDouble `._` companions macOS writes on non-Apple volumes) before returning.
///
/// Required (else ``BackupDestinationRefusal/unsupportedFilesystem``): create a file exclusively,
/// write and `fsync` it, `fsync` its folder, rename a file over an existing one (the set's own
/// temp files), and rename a file to a new name. Measured: `F_FULLFSYNC`, `fchmod(0444)` being
/// kept, `renamex_np(RENAME_EXCL)` refusing an existing name, `link(2)`, the journal flag and the
/// file-size limit.
enum VolumeProbe {
    static let folderPrefix = ".TruongRoom-probe-"
    static let appleDoublePrefix = "._"
    /// `MNT_JOURNALED` (sys/mount.h).
    static let journaledFlag: UInt32 = 0x0080_0000

    struct Unsupported: Error {
        let step: String
        let errorNumber: Int32
    }

    static func probe(in folder: URL) throws -> BackupVolumeCapabilities {
        let probeName = folderPrefix + UUID().uuidString.lowercased()
        let probe = folder.appending(path: probeName, directoryHint: .isDirectory)
        let made = try pathSyscall(probe) { path in mkdir(path, 0o755) }
        guard made.succeeded else {
            // A folder the app may not write is "unavailable" or "read-only", not a format problem.
            throw POSIXErrorMapping.error(errno: made.errorNumber, operation: "test the backup location")
        }
        defer { cleanUp(probe, name: probeName, in: folder) }

        let a = probe.appending(path: "a", directoryHint: .notDirectory)
        let b = probe.appending(path: "b", directoryHint: .notDirectory)
        let c = probe.appending(path: "c", directoryHint: .notDirectory)
        let d = probe.appending(path: "d", directoryHint: .notDirectory)

        // A file, written and flushed.
        let opened = try pathSyscall(a) { path in open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644) }
        guard opened.succeeded else { throw Unsupported(step: "create", errorNumber: opened.errorNumber) }
        var fullFsync = false
        var lockedModes = false
        do {
            let block = [UInt8](repeating: 0x5A, count: 4096)
            let written = block.withUnsafeBytes { write(opened.value, $0.baseAddress, $0.count) }
            guard written == 4096 else { throw Unsupported(step: "write", errorNumber: errno) }
            guard fsync(opened.value) == 0 else { throw Unsupported(step: "fsync", errorNumber: errno) }
            fullFsync = fcntl(opened.value, F_FULLFSYNC) == 0
            if fchmod(opened.value, 0o444) == 0 {
                var info = stat()
                lockedModes = fstat(opened.value, &info) == 0 && (info.st_mode & 0o777) == 0o444
            }
        } catch {
            close(opened.value)
            throw error
        }
        close(opened.value)
        if lockedModes {
            // Persisted after close too (some volumes report the mode only while open).
            if let info = try lstatIfPresent(a, operation: "inspect probe file") { lockedModes = (info.st_mode & 0o777) == 0o444 }
        }
        try writeSmall(b)

        // Exclusive rename: must work and must refuse an existing name.
        var exclusive = false
        let excl = try pathSyscall(a, c) { from, to in renamex_np(from, to, UInt32(RENAME_EXCL)) }
        if excl.succeeded {
            let refused = try pathSyscall(c, b) { from, to in renamex_np(from, to, UInt32(RENAME_EXCL)) }
            exclusive = !refused.succeeded && refused.errorNumber == EEXIST
            if refused.succeeded {
                // It overwrote: recreate c from b so the later steps have both files.
                try writeSmall(b)
                let back = try pathSyscall(b, c) { from, to in rename(from, to) }
                guard back.succeeded else { throw Unsupported(step: "rename", errorNumber: back.errorNumber) }
                try writeSmall(b)
            }
        } else {
            let plain = try pathSyscall(a, c) { from, to in rename(from, to) }
            guard plain.succeeded else { throw Unsupported(step: "rename", errorNumber: plain.errorNumber) }
        }

        // Hard links.
        let linked = try pathSyscall(c, d) { from, to in link(from, to) }
        let hardLinks = linked.succeeded
        if hardLinks { _ = try pathSyscall(d) { path in unlink(path) } }

        // Rename over an existing file (the set's own `<name>.tmp` → `<name>` writes).
        let replaced = try pathSyscall(c, b) { from, to in rename(from, to) }
        guard replaced.succeeded else { throw Unsupported(step: "replace", errorNumber: replaced.errorNumber) }

        // The folder flush.
        let directory = try pathSyscall(probe) { path in open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        guard directory.succeeded else { throw Unsupported(step: "open folder", errorNumber: directory.errorNumber) }
        let folderSynced = fsync(directory.value) == 0
        close(directory.value)
        guard folderSynced else { throw Unsupported(step: "fsync folder", errorNumber: errno) }

        var system = statfs()
        let status = try withFileSystemPath(probe) { path in statfs(path, &system) }
        let format = status == 0 ? formatToken(system.f_fstypename) : "unknown"
        let journaled = format == "apfs" || (status == 0 && (system.f_flags & journaledFlag) != 0)
        let bits = try withFileSystemPath(probe) { path in pathconf(path, _PC_FILESIZEBITS) }
        // A limit is reported only where it can matter (FAT: 33 bits, 4 GiB − 1); APFS reports 56.
        let maximum: Int64? = bits > 0 && bits <= 40 ? (Int64(1) << Int64(bits - 1)) - 1 : nil
        return BackupVolumeCapabilities(
            format: format, exclusiveRename: exclusive, hardLinks: hardLinks, lockedFileModes: lockedModes, fullFsync: fullFsync,
            journaled: journaled, maximumFileBytes: maximum
        )
    }

    private static func writeSmall(_ url: URL) throws {
        _ = try pathSyscall(url) { path in unlink(path) }
        let opened = try pathSyscall(url) { path in open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644) }
        guard opened.succeeded else { throw Unsupported(step: "create", errorNumber: opened.errorNumber) }
        let written = [UInt8](repeating: 0x42, count: 16).withUnsafeBytes { write(opened.value, $0.baseAddress, $0.count) }
        close(opened.value)
        guard written == 16 else { throw Unsupported(step: "write", errorNumber: errno) }
    }

    /// `.TruongRoom-probe-<lowercase uuid>`.
    static func isProbeFolderName(_ name: String) -> Bool {
        guard name.hasPrefix(folderPrefix) else { return false }
        let suffix = String(name.dropFirst(folderPrefix.count))
        return UUID(uuidString: suffix)?.uuidString.lowercased() == suffix
    }

    /// Removes a probe folder left by a crash (its fixed names only); true when the folder is gone.
    static func removeStale(_ probe: URL) -> Bool {
        guard isProbeFolderName(probe.lastPathComponent), (try? BackupSetFiles.isRealFolder(probe)) == true else { return false }
        cleanUp(probe, name: probe.lastPathComponent, in: probe.deletingLastPathComponent())
        return (try? lstatIfPresent(probe, operation: "inspect probe folder")) == nil
    }

    /// Removes only the probe's own names (and their `._` companions), then the folder and its
    /// own `._` companion in the parent; best effort (a leftover hidden folder is harmless).
    private static func cleanUp(_ probe: URL, name: String, in parent: URL) {
        for entry in ["a", "b", "c", "d"] {
            for candidate in [entry, appleDoublePrefix + entry] {
                _ = try? pathSyscall(probe.appending(path: candidate, directoryHint: .notDirectory)) { path in unlink(path) }
            }
        }
        _ = try? pathSyscall(probe) { path in rmdir(path) }
        _ = try? pathSyscall(parent.appending(path: appleDoublePrefix + name, directoryHint: .notDirectory)) { path in unlink(path) }
    }

    /// `statfs.f_fstypename` as a manifest token: lowercase letters and digits, at most 16.
    static func formatToken(_ raw: (CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
                                    CChar, CChar, CChar)) -> String {
        var name = raw
        let text = withUnsafeBytes(of: &name) { bytes -> String in
            let end = bytes.firstIndex(of: 0) ?? bytes.count
            return String(decoding: bytes[0..<end], as: UTF8.self)
        }
        let token = String(text.lowercased().unicodeScalars.filter { ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") }
            .map(Character.init).prefix(16))
        return token.isEmpty ? "unknown" : token
    }
}
