import Darwin
import Foundation
import PhotoContracts
import PhotoDomain

/// File-system side of the Folders panel (S19b; S19 brief sections 5.1–5.2): the disk step of a
/// journaled folder rename, move or new subfolder, and the facts Locate Missing Folder checks.
///
/// Confinement rules, all enforced here and tested on APFS clone trees only:
/// - Every path is `<root>/<relative path>`; the relative path is walked one component at a time
///   with `openat(…, O_NOFOLLOW | O_DIRECTORY)`, so a symbolic link anywhere inside the root is
///   refused, never followed: nothing can be reached outside a catalogued root.
/// - A rename is `renameatx_np(…, RENAME_EXCL)` between two folders of the same root on one
///   volume: it never overwrites or merges, and an existing target is `targetExists`.
/// - Nothing is ever deleted, truncated or copied. A new subfolder is one `mkdirat`.
/// - After the rename (or mkdir) returns, both parent folders are flushed (`F_FULLFSYNC`).
public struct FolderOperations: FolderFileAccess {
    /// `RENAME_EXCL` of `<stdio.h>` (`renameatx_np` flags).
    static let renameExclusive: UInt32 = 0x0000_0004

    public init() {}

    // MARK: Walking inside a root

    /// A folder inside a root, opened without following any link, or the errno of the component
    /// that could not be opened.
    struct Walk {
        let descriptor: Int32
        let errorNumber: Int32

        var succeeded: Bool { descriptor >= 0 }
    }

    static func components(_ relativePath: String) -> [String] {
        relativePath.isEmpty ? [] : relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    }

    /// Opens `<root>/<relativePath>` as a folder. The root itself is opened by its path (the
    /// user chose it); every component below it must be a real folder.
    static func walk(root: URL, relativePath: String) throws -> Walk {
        guard FolderPaths.isValidFolderPath(relativePath) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "folder path is not a safe relative path")
        }
        let opened = try pathSyscall(root) { path in open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        guard opened.succeeded else { return Walk(descriptor: -1, errorNumber: opened.errorNumber) }
        var descriptor = opened.value
        for component in components(relativePath) {
            let next = component.withCString { name in openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
            var code = next < 0 ? errno : 0
            if next < 0, code == ENOTDIR || code == ELOOP {
                // open(2) reports a link as ELOOP or ENOTDIR depending on which check runs first;
                // a link is always reported as a link (`symbolicLink`), never as "not a folder".
                var info = stat()
                let isLink = component.withCString { name in fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) } == 0 && (info.st_mode & S_IFMT) == S_IFLNK
                code = isLink ? ELOOP : ENOTDIR
            }
            close(descriptor)
            guard next >= 0 else { return Walk(descriptor: -1, errorNumber: code) }
            descriptor = next
        }
        return Walk(descriptor: descriptor, errorNumber: 0)
    }

    /// `lstat` of one name inside an open folder; nil when nothing is there.
    static func entry(in directory: Int32, name: String, operation: String) throws -> stat? {
        var info = stat()
        let result = name.withCString { fstatat(directory, $0, &info, AT_SYMLINK_NOFOLLOW) }
        if result == 0 { return info }
        let code = errno
        if code == ENOENT { return nil }
        throw POSIXErrorMapping.error(errno: code, operation: operation)
    }

    static func refusal(forWalkError code: Int32, missing: FolderOperationRefusal) -> FolderOperationRefusal {
        switch code {
        case ELOOP: .symbolicLink
        case ENOTDIR: .sourceNotAFolder
        case EACCES, EPERM: .needsWriteAccess
        default: missing
        }
    }

    // MARK: State

    public func entryState(root: URL, relativePath: String) throws -> FolderEntryState {
        guard FolderPaths.isValidFolderPath(relativePath) else { return .other }
        if relativePath.isEmpty {
            guard let info = try lstatIfPresent(root, operation: "stat root folder") else { return .absent }
            return info.isDirectory ? .folder : .other
        }
        let parent = try Self.walk(root: root, relativePath: FolderPaths.parent(of: relativePath))
        guard parent.succeeded else {
            switch parent.errorNumber {
            case ENOENT: return .absent
            case ELOOP, ENOTDIR: return .other
            default: throw POSIXErrorMapping.error(errno: parent.errorNumber, operation: "open folder")
            }
        }
        defer { close(parent.descriptor) }
        guard let info = try Self.entry(in: parent.descriptor, name: FolderPaths.lastComponent(of: relativePath), operation: "stat folder") else {
            return .absent
        }
        return info.isDirectory ? .folder : .other
    }

    public func exactEntryState(root: URL, relativePath: String) throws -> FolderEntryState {
        let state = try entryState(root: root, relativePath: relativePath)
        guard state == .folder, !relativePath.isEmpty else { return state }
        let parent = try Self.walk(root: root, relativePath: FolderPaths.parent(of: relativePath))
        guard parent.succeeded else {
            switch parent.errorNumber {
            case ENOENT: return .absent
            case ELOOP, ENOTDIR: return .other
            default: throw POSIXErrorMapping.error(errno: parent.errorNumber, operation: "open folder")
            }
        }
        defer { close(parent.descriptor) }
        return try Self.containsExactName(FolderPaths.lastComponent(of: relativePath), in: parent.descriptor) ? .folder : .absent
    }

    /// True when the open folder lists an entry whose stored name has exactly these UTF-8 bytes
    /// (readdir reports names as stored, unlike a case- or normalization-insensitive lookup).
    static func containsExactName(_ name: String, in directory: Int32) throws -> Bool {
        let copy = dup(directory)
        guard copy >= 0 else { throw POSIXErrorMapping.error(errno: errno, operation: "read folder") }
        guard let stream = fdopendir(copy) else {
            let code = errno
            close(copy)
            throw POSIXErrorMapping.error(errno: code, operation: "read folder")
        }
        defer { closedir(stream) }
        rewinddir(stream)
        let wanted = Array(name.utf8)
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                let code = errno
                if code != 0 { throw POSIXErrorMapping.error(errno: code, operation: "read folder") }
                return false
            }
            let length = Int(entry.pointee.d_namlen)
            guard length == wanted.count else { continue }
            let matches = withUnsafeBytes(of: entry.pointee.d_name) { raw in raw.prefix(length).elementsEqual(wanted) }
            if matches { return true }
        }
    }

    // MARK: Rename and move

    /// What a rename needs once it passed every check.
    struct RenamePlan {
        let fromParent: Int32
        let toParent: Int32
        let fromName: String
        let toName: String
        /// The target name is the source itself under another spelling (a case-only or
        /// normalization-only rename on a volume that treats them as one name).
        let sameEntry: Bool

        func closeDescriptors() {
            close(fromParent)
            if toParent != fromParent { close(toParent) }
        }
    }

    static func planRename(root: URL, from: String, to: String) throws -> Result<RenamePlan, FolderOperationRefusal> {
        guard !from.isEmpty else { return .failure(.rootFolder) }
        guard ImportPaths.isSafeRelativePath(from), ImportPaths.isSafeRelativePath(to) else { return .failure(.unsafePath) }
        let toName = FolderPaths.lastComponent(of: to)
        switch FolderPaths.validatedName(toName) {
        case .failure(let problem): return .failure(.invalidName(problem))
        case .success(let name): guard name.utf8.elementsEqual(toName.utf8) else { return .failure(.invalidName(.forbiddenCharacter)) }
        }
        guard !FolderPaths.isSameOrInside(to, folder: from) else { return .failure(.intoItself) }
        let fromParent = try walk(root: root, relativePath: FolderPaths.parent(of: from))
        guard fromParent.succeeded else { return .failure(refusal(forWalkError: fromParent.errorNumber, missing: .sourceMissing)) }
        var keep = false
        defer { if !keep { close(fromParent.descriptor) } }
        let fromName = FolderPaths.lastComponent(of: from)
        guard let source = try entry(in: fromParent.descriptor, name: fromName, operation: "stat folder") else { return .failure(.sourceMissing) }
        guard (source.st_mode & S_IFMT) != S_IFLNK else { return .failure(.symbolicLink) }
        guard source.isDirectory else { return .failure(.sourceNotAFolder) }
        let toParent = try walk(root: root, relativePath: FolderPaths.parent(of: to))
        guard toParent.succeeded else { return .failure(refusal(forWalkError: toParent.errorNumber, missing: .targetParentMissing)) }
        var keepTarget = false
        defer { if !keepTarget { close(toParent.descriptor) } }
        var fromInfo = stat()
        var toInfo = stat()
        guard fstat(fromParent.descriptor, &fromInfo) == 0, fstat(toParent.descriptor, &toInfo) == 0 else {
            throw POSIXErrorMapping.error(errno: errno, operation: "stat parent folders")
        }
        guard fromInfo.st_dev == toInfo.st_dev, source.st_dev == toInfo.st_dev else { return .failure(.differentVolume) }
        var sameEntry = false
        if let existing = try entry(in: toParent.descriptor, name: toName, operation: "stat target") {
            // The same folder under another spelling (case or normalization) is a rename; anything
            // else there is never replaced or merged.
            guard existing.st_ino == source.st_ino, existing.st_dev == source.st_dev, fromInfo.st_ino == toInfo.st_ino else {
                return .failure(.targetExists)
            }
            sameEntry = true
        }
        keep = true
        keepTarget = true
        return .success(RenamePlan(fromParent: fromParent.descriptor, toParent: toParent.descriptor, fromName: fromName, toName: toName, sameEntry: sameEntry))
    }

    public func preflightRename(root: URL, from: String, to: String) -> FolderOperationRefusal? {
        do {
            switch try Self.planRename(root: root, from: from, to: to) {
            case .success(let plan):
                plan.closeDescriptors()
                return nil
            case .failure(let refusal):
                return refusal
            }
        } catch {
            return Self.refusal(for: error)
        }
    }

    static func refusal(for error: any Error) -> FolderOperationRefusal {
        switch (error as? PhotoError)?.code {
        case .permissionDenied: .needsWriteAccess
        case .sourceUnavailable: .rootUnavailable
        default: .unsafePath
        }
    }

    public func rename(root: URL, from: String, to: String, afterRename: () -> Void) throws {
        let plan: RenamePlan
        switch try Self.planRename(root: root, from: from, to: to) {
        case .success(let value): plan = value
        case .failure(let refusal):
            throw PhotoError(
                refusal == .needsWriteAccess ? .permissionDenied : .invalidInput, detail: refusal == .targetExists ? .targetExists : nil,
                safeDiagnostic: "folder rename refused: \(Self.name(of: refusal))"
            )
        }
        defer { plan.closeDescriptors() }
        // A case-only rename names the same entry, so the exclusive flag would refuse it.
        let flags: UInt32 = plan.sameEntry ? 0 : Self.renameExclusive
        let result = plan.fromName.withCString { source in
            plan.toName.withCString { target in renameatx_np(plan.fromParent, source, plan.toParent, target, flags) }
        }
        guard result == 0 else {
            let code = errno
            if code == EEXIST || code == ENOTEMPTY {
                throw PhotoError(.invalidInput, detail: .targetExists, safeDiagnostic: "folder rename refused: the target exists")
            }
            throw POSIXErrorMapping.error(errno: code, operation: "rename folder")
        }
        afterRename()
        try FileDurability.fullSync(fileDescriptor: plan.fromParent, operation: "flush folder after rename")
        if plan.toParent != plan.fromParent {
            try FileDurability.fullSync(fileDescriptor: plan.toParent, operation: "flush folder after rename")
        }
    }

    /// A short, path-free name of a refusal for diagnostics.
    static func name(of refusal: FolderOperationRefusal) -> String {
        switch refusal {
        case .rootFolder: "rootFolder"
        case .invalidName(let problem): "invalidName(\(problem.rawValue))"
        case .unsafePath: "unsafePath"
        case .sourceMissing: "sourceMissing"
        case .sourceNotAFolder: "sourceNotAFolder"
        case .targetExists: "targetExists"
        case .targetParentMissing: "targetParentMissing"
        case .intoItself: "intoItself"
        case .symbolicLink: "symbolicLink"
        case .differentVolume: "differentVolume"
        case .needsWriteAccess: "needsWriteAccess"
        case .pendingOperation: "pendingOperation"
        case .busy: "busy"
        case .readOnlyCatalog: "readOnlyCatalog"
        case .rootUnavailable: "rootUnavailable"
        }
    }

    // MARK: New subfolder

    public func preflightCreate(root: URL, relativePath: String) -> FolderOperationRefusal? {
        guard ImportPaths.isSafeRelativePath(relativePath) else { return .unsafePath }
        let name = FolderPaths.lastComponent(of: relativePath)
        switch FolderPaths.validatedName(name) {
        case .failure(let problem): return .invalidName(problem)
        case .success(let valid): guard valid.utf8.elementsEqual(name.utf8) else { return .invalidName(.forbiddenCharacter) }
        }
        do {
            let parent = try Self.walk(root: root, relativePath: FolderPaths.parent(of: relativePath))
            guard parent.succeeded else { return Self.refusal(forWalkError: parent.errorNumber, missing: .targetParentMissing) }
            defer { close(parent.descriptor) }
            return try Self.entry(in: parent.descriptor, name: name, operation: "stat new folder") == nil ? nil : .targetExists
        } catch {
            return Self.refusal(for: error)
        }
    }

    public func createFolder(root: URL, relativePath: String, afterCreate: () -> Void) throws {
        if let refusal = preflightCreate(root: root, relativePath: relativePath) {
            throw PhotoError(
                refusal == .needsWriteAccess ? .permissionDenied : .invalidInput, detail: refusal == .targetExists ? .targetExists : nil,
                safeDiagnostic: "new folder refused: \(Self.name(of: refusal))"
            )
        }
        let parent = try Self.walk(root: root, relativePath: FolderPaths.parent(of: relativePath))
        guard parent.succeeded else { throw POSIXErrorMapping.error(errno: parent.errorNumber, operation: "open parent folder") }
        defer { close(parent.descriptor) }
        let result = FolderPaths.lastComponent(of: relativePath).withCString { mkdirat(parent.descriptor, $0, 0o755) }
        guard result == 0 else {
            let code = errno
            if code == EEXIST {
                throw PhotoError(.invalidInput, detail: .targetExists, safeDiagnostic: "new folder refused: the target exists")
            }
            throw POSIXErrorMapping.error(errno: code, operation: "create folder")
        }
        afterCreate()
        try FileDurability.fullSync(fileDescriptor: parent.descriptor, operation: "flush folder after mkdir")
    }

    // MARK: Facts

    public func fileFacts(
        root: URL, relativePath: String, hashContent: Bool, isCancelled: @escaping @Sendable () -> Bool
    ) throws -> FolderFileFacts? {
        guard ImportPaths.isSafeRelativePath(relativePath) else { return nil }
        let parent = try Self.walk(root: root, relativePath: FolderPaths.parent(of: relativePath))
        guard parent.succeeded else {
            switch parent.errorNumber {
            case ENOENT, ELOOP, ENOTDIR: return nil
            default: throw POSIXErrorMapping.error(errno: parent.errorNumber, operation: "open folder of file")
            }
        }
        defer { close(parent.descriptor) }
        let descriptor = FolderPaths.lastComponent(of: relativePath).withCString { openat(parent.descriptor, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard descriptor >= 0 else {
            let code = errno
            switch code {
            case ENOENT, ELOOP: return nil
            default: throw POSIXErrorMapping.error(errno: code, operation: "open file read-only")
            }
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw POSIXErrorMapping.error(errno: errno, operation: "stat file") }
        guard info.isRegularFile else { return nil }
        let path = try LocationKey.onDiskPath(of: descriptor)
        let volume = volumeUUID(of: URL(fileURLWithPath: path, isDirectory: false))
        var contentHash: PhotoDomain.SHA256Digest?
        if hashContent {
            let hashed = try StreamingSHA256.digest(readingFrom: descriptor, operation: "hash relocated file", isCancelled: isCancelled)
            guard hashed.byteCount == Int64(info.st_size) else {
                throw PhotoError(.ioFailure, retryability: .transient, safeDiagnostic: "file changed size while it was hashed")
            }
            contentHash = hashed.digest
        }
        return FolderFileFacts(
            byteLength: Int64(info.st_size), locationKey: LocationKey.make(volumeUUID: volume, onDiskPath: path), volumeUUID: volume,
            contentHash: contentHash
        )
    }

    /// The on-disk path of a folder as the volume reports it (`F_GETPATH`).
    static func onDiskPath(ofFolder url: URL) throws -> String {
        let opened = try pathSyscall(url) { path in open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        guard opened.succeeded else { throw POSIXErrorMapping.error(errno: opened.errorNumber, operation: "open folder") }
        defer { close(opened.value) }
        return try LocationKey.onDiskPath(of: opened.value)
    }

    public func derivedLocationKey(root: URL, relativePath: String) throws -> PhotoDomain.SHA256Digest {
        guard ImportPaths.isSafeRelativePath(relativePath) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "location path is not a safe relative path")
        }
        let rootPath = try Self.onDiskPath(ofFolder: root)
        let base = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return LocationKey.make(volumeUUID: volumeUUID(of: root), onDiskPath: base + relativePath)
    }

    public func relativePath(of inner: URL, inside outer: URL) -> String? {
        guard let outerPath = try? Self.onDiskPath(ofFolder: outer), let innerPath = try? Self.onDiskPath(ofFolder: inner) else { return nil }
        if innerPath.utf8.elementsEqual(outerPath.utf8) { return "" }
        let prefix = outerPath.hasSuffix("/") ? outerPath : outerPath + "/"
        guard innerPath.utf8.starts(with: prefix.utf8) else { return nil }
        let relative = String(decoding: Array(innerPath.utf8.dropFirst(prefix.utf8.count)), as: UTF8.self)
        return ImportPaths.isSafeRelativePath(relative) ? relative : nil
    }

    public func isSameFolder(_ a: URL, _ b: URL) -> Bool {
        guard let first = try? Self.identity(a), let second = try? Self.identity(b) else { return false }
        return first == second
    }

    struct Identity: Equatable {
        let device: Int32
        let inode: UInt64
    }

    static func identity(_ url: URL) throws -> Identity {
        try withFileSystemPath(url) { path in
            var info = stat()
            guard stat(path, &info) == 0 else { throw POSIXErrorMapping.error(errno: errno, operation: "stat folder") }
            guard info.isDirectory else { throw PhotoError(.invalidInput, safeDiagnostic: "not a folder") }
            return Identity(device: info.st_dev, inode: info.st_ino)
        }
    }

    public func volumeUUID(of url: URL) -> String? {
        try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    }
}
