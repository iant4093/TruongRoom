import Darwin
import Foundation
import PhotoContracts
import PhotoDomain

/// Destination-folder operations of S21d (S21 brief 5.4): subfolders made component by
/// component below an opened root, never through a symlink, and folder identity for "same folder
/// as original" grants (the folder the user chose must be the source root itself).
///
/// Each component is created with `mkdirat(dirfd, name, 0755)`; `EEXIST` is accepted only when
/// `fstatat(dirfd, name, AT_SYMLINK_NOFOLLOW)` shows a directory; then the component is opened
/// `O_DIRECTORY|O_NOFOLLOW` and becomes the next `dirfd`. A symlink, a file or anything else in
/// the way is `permissionDenied`. Each new directory's parent is flushed. Nothing is removed.
public struct OutputRootAccess: OutputRootAccessing {
    public init() {}

    public func prepareSubfolder(_ subpath: String, in root: URL) throws(PhotoError) -> URL {
        try walk(subpath, in: root, create: true) ?? root
    }

    public func existingSubfolder(_ subpath: String, in root: URL) throws(PhotoError) -> URL? {
        try walk(subpath, in: root, create: false)
    }

    public func isSameFolder(_ first: URL, _ second: URL) -> Bool {
        var a = stat()
        var b = stat()
        guard (try? pathSyscall(first) { path in stat(path, &a) })?.succeeded == true,
              (try? pathSyscall(second) { path in stat(path, &b) })?.succeeded == true
        else { return false }
        return a.isDirectory && b.isDirectory && a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }

    /// Opens `root`, then each component of `subpath` (creating it when `create`). Returns the
    /// final folder's URL, or nil when `create` is false and a component is missing.
    private func walk(_ subpath: String, in root: URL, create: Bool) throws(PhotoError) -> URL? {
        guard ExportDestinationSpec.isSafeSubpath(subpath) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the export subfolder is not a safe relative path")
        }
        do {
            let opened = try pathSyscall(root) { path in open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
            guard opened.succeeded else {
                throw POSIXErrorMapping.error(errno: opened.errorNumber, operation: "open export destination")
            }
            var directory = opened.value
            defer { close(directory) }
            var url = root
            for component in subpath.split(separator: "/") {
                let name = String(component)
                var info = stat()
                var exists = name.withCString { fstatat(directory, $0, &info, AT_SYMLINK_NOFOLLOW) } == 0
                if !exists {
                    let code = errno
                    guard code == ENOENT else { throw POSIXErrorMapping.error(errno: code, operation: "stat export subfolder") }
                    guard create else { return nil }
                    if name.withCString({ mkdirat(directory, $0, 0o755) }) != 0 {
                        let made = errno
                        guard made == EEXIST else { throw POSIXErrorMapping.error(errno: made, operation: "create export subfolder") }
                    } else {
                        try FileDurability.fullSync(fileDescriptor: directory, operation: "flush export folder")
                    }
                    exists = name.withCString { fstatat(directory, $0, &info, AT_SYMLINK_NOFOLLOW) } == 0
                    guard exists else { throw POSIXErrorMapping.error(errno: errno, operation: "stat export subfolder") }
                }
                guard info.isDirectory else {
                    throw PhotoError(.permissionDenied,
                                     safeDiagnostic: "A file or alias is in the way of the export subfolder; nothing was written there.")
                }
                let next = name.withCString { openat(directory, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
                guard next >= 0 else { throw POSIXErrorMapping.error(errno: errno, operation: "open export subfolder") }
                close(directory)
                directory = next
                url = url.appending(path: name, directoryHint: .isDirectory)
            }
            return url
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "prepare export subfolder")
        }
    }
}
