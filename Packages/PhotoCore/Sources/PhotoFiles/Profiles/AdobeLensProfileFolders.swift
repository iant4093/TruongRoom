import Darwin
import Foundation
import PhotoContracts

/// ADR-142 item 2: the only folders Find Adobe Lens Profiles on This Mac may read. Adobe DNG Converter and
/// Camera Raw install their lens profiles (LCP) in Adobe's shared Camera Raw folders:
///
/// ```text
/// /Library/Application Support/Adobe/CameraRaw/LensProfiles      (all users)
/// ~/Library/Application Support/Adobe/CameraRaw/LensProfiles     (this account)
/// ```
///
/// Never the Lightroom Classic application bundle (AGENTS.md: the user's Lightroom installation is
/// never a profile source), never any other folder, and never at launch or in the background: this type only
/// locates and validates; the caller reads when the user clicks Find. A folder is offered for reading only if
///
/// - `lstat` finds a directory (a symbolic link is refused, never followed);
/// - its resolved path (`realpath`) equals the expected path: no ancestor is a link that could lead elsewhere,
///   such as into an application bundle;
/// - no component of the resolved path ends in `.app` (no application bundle at all);
/// - it can be opened (`O_DIRECTORY | O_NOFOLLOW`); a sandbox or permission refusal is reported as unreadable.
///
/// "~" is the account's real home folder (`getpwuid`), not the sandbox container's. The sandboxed app reads
/// the per-user folder through the read-only entitlement exception for exactly that folder (ADR-142, NOTES D2);
/// without it the folder is reported unreadable and the guide offers Import LCP Files….
public struct AdobeLensProfileFolders: AdobeLensProfileLocating {
    /// The all-users folder.
    public static let allUsersPath = "/Library/Application Support/Adobe/CameraRaw/LensProfiles"
    /// The per-user folder, relative to the home folder.
    public static let homeRelativePath = "Library/Application Support/Adobe/CameraRaw/LensProfiles"

    struct Candidate: Sendable, Hashable {
        let kind: AdobeLensProfileFolderKind
        let path: String
        let displayPath: String
    }

    let candidates: [Candidate]
    /// UI-test override only: every folder must resolve inside this folder (the app's container).
    let requiredAncestor: String?

    /// The two allowed folders for the account whose home folder is `home` (default: the real home folder).
    public static func standard(home: String = AdobeLensProfileFolders.realHomeFolder()) -> AdobeLensProfileFolders {
        let home = home.hasSuffix("/") ? String(home.dropLast()) : home
        return AdobeLensProfileFolders(candidates: [
            Candidate(kind: .allUsers, path: allUsersPath, displayPath: allUsersPath),
            Candidate(kind: .currentUser, path: home + "/" + homeRelativePath, displayPath: "~/" + homeRelativePath),
        ], requiredAncestor: nil)
    }

    /// The UI-test guard's override (launch arguments, honoured only for a UI-test run): fixture folders that
    /// must resolve inside `container` (the app's sandbox container), so an automated run can never read the
    /// user's own Adobe folders, a Lightroom bundle or anything outside the app's own data. A folder outside
    /// the container is refused, never read.
    public static func uiTestOverride(allUsers: String?, currentUser: String?, container: String) -> AdobeLensProfileFolders {
        var candidates: [Candidate] = []
        if let allUsers { candidates.append(Candidate(kind: .allUsers, path: allUsers, displayPath: "(UI-test fixture) all users")) }
        if let currentUser { candidates.append(Candidate(kind: .currentUser, path: currentUser, displayPath: "(UI-test fixture) this account")) }
        return AdobeLensProfileFolders(candidates: candidates, requiredAncestor: container)
    }

    /// The real all-users folder only (ADR-142 item 8: the lease-12 real-use Find run). Never the per-user folder, so an
    /// automated run never reads the account's own Adobe folder.
    public static func realAllUsersOnly() -> AdobeLensProfileFolders {
        AdobeLensProfileFolders(candidates: [Candidate(kind: .allUsers, path: allUsersPath, displayPath: allUsersPath)], requiredAncestor: nil)
    }

    /// The locator for one launch (the composition root's choice, testable here). Outside the UI-test guard
    /// (`uiTestRun` false) the launch arguments are ignored and the standard two folders are used. Under it: the
    /// container fixture override when either fixture path is given (refused outside `container`); else, with
    /// `realAllUsersOnly` (`-TRAdobeLensProfilesRealAllUsers YES`), the real all-users folder alone; else the standard
    /// two folders, as before.
    public static func forLaunch(
        uiTestRun: Bool, fixtureAllUsers: String?, fixtureCurrentUser: String?, realAllUsersOnly: Bool, container: String
    ) -> AdobeLensProfileFolders {
        guard uiTestRun else { return .standard() }
        if fixtureAllUsers != nil || fixtureCurrentUser != nil {
            return .uiTestOverride(allUsers: fixtureAllUsers, currentUser: fixtureCurrentUser, container: container)
        }
        return realAllUsersOnly ? .realAllUsersOnly() : .standard()
    }

    init(candidates: [Candidate], requiredAncestor: String?) {
        self.candidates = candidates
        self.requiredAncestor = requiredAncestor
    }

    /// The paths this locator would consider (for tests and diagnostics; never read here).
    public var consideredPaths: [String] { candidates.map(\.path) }

    public func locate() -> [AdobeLensProfileFolderLocation] {
        candidates.map { candidate in
            let state = Self.validate(candidate.path, requiredAncestor: requiredAncestor)
            if let state {
                return AdobeLensProfileFolderLocation(kind: candidate.kind, displayPath: candidate.displayPath, url: nil, unavailable: state)
            }
            return AdobeLensProfileFolderLocation(
                kind: candidate.kind, displayPath: candidate.displayPath, url: URL(filePath: candidate.path, directoryHint: .isDirectory),
                unavailable: nil
            )
        }
    }

    /// nil when the folder may be read; otherwise why not.
    static func validate(_ path: String, requiredAncestor: String?) -> AdobeLensProfileFolderState? {
        guard path.hasPrefix("/"), !path.contains("\0") else { return .refused("not an absolute path") }
        let expected = Self.standardized(path)
        var info = stat()
        if lstat(expected, &info) != 0 {
            let code = errno
            if code == ENOENT || code == ENOTDIR { return .notFound }
            if code == EPERM || code == EACCES { return .unreadable("TruongRoom is not allowed to read this folder") }
            return .unreadable(String(cString: strerror(code)))
        }
        if (info.st_mode & S_IFMT) == S_IFLNK { return .refused("it is a symbolic link (not followed)") }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { return .refused("it is not a folder") }
        guard let resolvedPointer = realpath(expected, nil) else {
            let code = errno
            return code == EPERM || code == EACCES ? .unreadable("TruongRoom is not allowed to read this folder") : .unreadable(String(cString: strerror(code)))
        }
        let resolved = String(cString: resolvedPointer)
        free(resolvedPointer)
        // A linked ancestor could lead anywhere, an application bundle included. macOS's own top-level links
        // (/tmp, /var, /etc → /private/…) are allowed only for the UI-test container check below; the two
        // allowed folders never pass through them.
        guard resolved == expected || Self.systemAlias(expected) == resolved else { return .refused("it is reached through a symbolic link (not followed)") }
        if resolved.split(separator: "/").contains(where: { $0.lowercased().hasSuffix(".app") }) {
            return .refused("it is inside an application bundle")
        }
        if let requiredAncestor {
            guard let ancestorPointer = realpath(requiredAncestor, nil) else { return .refused("outside the app's own folder") }
            let ancestor = String(cString: ancestorPointer)
            free(ancestorPointer)
            guard resolved.hasPrefix(ancestor.hasSuffix("/") ? ancestor : ancestor + "/") else { return .refused("outside the app's own folder") }
        }
        let fd = open(expected, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let code = errno
            return code == EPERM || code == EACCES ? .unreadable("TruongRoom is not allowed to read this folder") : .unreadable(String(cString: strerror(code)))
        }
        close(fd)
        return nil
    }

    /// "/a//b/./c/" → "/a/b/c" (no ".." resolution: a path holding ".." is compared after realpath and fails).
    static func standardized(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).filter { $0 != "." }
        return "/" + parts.joined(separator: "/")
    }

    /// macOS's fixed top-level aliases: `/tmp/x` resolves to `/private/tmp/x` (also /var, /etc).
    static func systemAlias(_ path: String) -> String? {
        for alias in ["/tmp", "/var", "/etc"] where path == alias || path.hasPrefix(alias + "/") {
            return "/private" + path
        }
        return nil
    }

    /// The account's real home folder (the sandbox container is not it).
    public static func realHomeFolder() -> String {
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
            let home = String(cString: directory)
            if !home.isEmpty { return home }
        }
        return NSHomeDirectory()
    }
}
