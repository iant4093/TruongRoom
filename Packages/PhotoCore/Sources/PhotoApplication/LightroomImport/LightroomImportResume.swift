import Foundation
import PhotoContracts
import PhotoDomain

// Follow-up round 2 (item 1): Resume when a folder the import reads originals from is not connected.
//
// A root the user chose to read originals from (`useFolder`) has a read-only bookmark. When Resume finds that bookmark
// no longer resolves (the disk is not attached, the folder was deleted), the photos still to come from that folder
// would silently become offline. Resume instead stops with a choice (``LightroomResumeOutcome/foldersNotConnected(_:)``):
// connect the folder and Resume again, or continue and import the remaining photos of those folders as offline. The
// second is explicit (``LightroomResumeFolderPolicy/importOffline(lrRootIDs:)`` names the roots the user accepted) and
// recorded in the per-photo report of every photo it makes offline (``LightroomResumeText/offlineByChoice`` on a master,
// ``LightroomResumeText/copyOfflineByChoice`` on its virtual copies).

/// What Resume does when a folder to read originals from is not connected.
public enum LightroomResumeFolderPolicy: Sendable, Hashable {
    /// Stop and ask (the default): nothing is imported as offline without the user's choice.
    case stopWhenNotConnected
    /// The user chose "Continue and import the remaining N photos as offline" for these Lightroom roots. A root that is
    /// not connected and not in the set still stops Resume with a new choice.
    case importOffline(lrRootIDs: Set<Int64>)
}

/// One folder to read originals from that Resume could not reach.
public struct LightroomUnconnectedFolder: Sendable, Hashable {
    public let lrRootID: Int64
    /// The folder's last path component as recorded at Start (never a full path), else the Lightroom root's name.
    public let displayName: String

    public init(lrRootID: Int64, displayName: String) {
        self.lrRootID = lrRootID
        self.displayName = displayName
    }
}

/// The choice Resume stops with, ready to show anywhere (sheet, banner, menu): its words are fixed here.
public struct LightroomResumeFolderChoice: Sendable, Hashable {
    public let importID: LightroomImportID
    /// In Lightroom root `id_local` order.
    public let folders: [LightroomUnconnectedFolder]
    /// N: the Lightroom photos the rest of the import still reads whose original lies in one of ``folders``: the masters
    /// after the last committed window (`id_local` greater than the import's cursor) whose file is under one of those
    /// roots, plus every virtual copy of such a master. Counted exactly on the staged copy of the catalog
    /// (``LightroomCatalogImportSource/remainingPhotoCount(underRoots:mastersAfter:)``). A photo among them that is
    /// skipped for its own reason (already imported, not a photo, path too long, size unknown) is not imported at all,
    /// so at most N are imported as offline.
    public let remainingPhotos: Int

    public init(importID: LightroomImportID, folders: [LightroomUnconnectedFolder], remainingPhotos: Int) {
        self.importID = importID
        self.folders = folders
        self.remainingPhotos = remainingPhotos
    }

    /// What "Continue" passes back to ``LightroomImportCoordinator/resume(importID:folders:)``.
    public var continuePolicy: LightroomResumeFolderPolicy { .importOffline(lrRootIDs: Set(folders.map(\.lrRootID))) }
    public var message: String { LightroomResumeText.message(folders.map(\.displayName)) }
    public var connectAdvice: String { LightroomResumeText.connectAdvice(folderCount: folders.count) }
    public var continueTitle: String { LightroomResumeText.continueTitle(remaining: remainingPhotos) }
    /// For UI tests and VoiceOver: `folders=K;remaining=N;roots=<id>,<id>` (counts and Lightroom ids only, no names).
    public var accessibilityValue: String {
        "folders=\(folders.count);remaining=\(remainingPhotos);roots=" + folders.map { String($0.lrRootID) }.joined(separator: ",")
    }
}

/// What Resume did.
public enum LightroomResumeOutcome: Sendable, Hashable {
    /// The import runs again (generation + 1).
    case resumed
    /// Nothing changed: the import is still interrupted or cancelled, its staged copy kept for the next Resume.
    case foldersNotConnected(LightroomResumeFolderChoice)
}

/// Fixed words of the choice and of the per-photo report lines (no paths; folder names only in the message).
public enum LightroomResumeText {
    public static func message(_ names: [String]) -> String {
        let quoted = names.prefix(3).map { "“\($0)”" }
        if names.count == 1 { return "The folder \(quoted[0]) that this import reads originals from is not connected." }
        let more = names.count > 3 ? " and \(names.count - 3) more" : ""
        return "\(names.count) folders this import reads originals from are not connected: " + quoted.joined(separator: ", ") + more + "."
    }

    public static func connectAdvice(folderCount: Int) -> String {
        folderCount == 1 ? "Connect the folder (or the disk it is on), then choose Resume."
            : "Connect the folders (or the disks they are on), then choose Resume."
    }

    /// The button: "Continue and import the remaining N photos as offline".
    public static func continueTitle(remaining: Int) -> String {
        "Continue and import the remaining \(remaining) \(remaining == 1 ? "photo" : "photos") as offline"
    }

    public static let continueHelp = "Their develop settings and organization are imported now; relink them when the folder is connected again."

    /// The per-photo report line of a master imported as offline by that choice.
    public static let offlineByChoice = "its folder was not connected at Resume: imported as offline by the user's choice (relink it later)"
    /// The line of a virtual copy whose master was.
    public static let copyOfflineByChoice = "its master's folder was not connected at Resume: offline with its master by the user's choice"
    /// A master whose folder was not connected without that choice (not reached: Resume stops first; kept so it is never silent).
    public static let folderNotConnected = "its folder was not connected: imported as offline"
}

extension LightroomImportPlanner {
    /// The roots to read originals from (`useFolder`) whose folder Resume cannot reach: no binding, or a bookmark that does
    /// not resolve (`resolved` holds the roots whose bookmark did). Names: the binding's, else the Lightroom root's, else
    /// a fixed one. In `id_local` order.
    public static func unconnectedFolders(
        decisions: [Int64: LightroomRootDecision], bindings: [LightroomRootBinding], resolved: Set<Int64>, rootNames: [Int64: String]
    ) -> [LightroomUnconnectedFolder] {
        let byRoot = Dictionary(bindings.map { ($0.lrRootID, $0) }, uniquingKeysWith: { first, _ in first })
        return decisions.filter { $0.value == .useFolder && !resolved.contains($0.key) }.keys.sorted().map { id in
            let name = byRoot[id]?.displayName ?? rootNames[id] ?? ""
            return LightroomUnconnectedFolder(
                lrRootID: id, displayName: name.isEmpty ? "Lightroom folder" : LightroomStoredText.prefix(name, maximumScalars: 255)
            )
        }
    }

    /// What Resume does about unconnected folders.
    public enum ResumeFolderStep: Sendable, Hashable {
        /// Go on; the photos of these roots import as offline by the user's choice (empty: nothing to decide).
        case proceed(offlineByChoice: Set<Int64>)
        /// Stop with the choice.
        case ask
    }

    /// No unconnected folder, or none of their photos still to come (N = 0: nothing would become offline; the copies and
    /// stacks phases read no originals): go on. Otherwise go on only when the user's choice covers every unconnected root.
    public static func resumeFolderStep(unconnected: Set<Int64>, remaining: Int, policy: LightroomResumeFolderPolicy) -> ResumeFolderStep {
        guard !unconnected.isEmpty, remaining > 0 else { return .proceed(offlineByChoice: []) }
        if case .importOffline(let accepted) = policy, unconnected.isSubset(of: accepted) { return .proceed(offlineByChoice: unconnected) }
        return .ask
    }

    /// The report line of a master read from a root to use whose folder is not connected (none when it is).
    public static func notConnectedLine(rootID: Int64, decision: LightroomRootDecision, connected: Bool, offlineByChoice: Set<Int64>) -> String? {
        guard decision == .useFolder, !connected else { return nil }
        return offlineByChoice.contains(rootID) ? LightroomResumeText.offlineByChoice : LightroomResumeText.folderNotConnected
    }

    /// ADR-115 area review GJ M-1: the report line of a master of a connected folder to use whose Lightroom relative path
    /// is not a safe relative path (empty, absolute, a `.` or `..` part, a NUL or backslash): it is never looked up on
    /// disk and imports offline, and the report says why.
    public static let unsafePathText = "its path in the Lightroom catalog is not a safe relative path: imported as offline"

    public static func unsafePathLine(decision: LightroomRootDecision, connected: Bool, relativePath: String) -> String? {
        guard decision == .useFolder, connected, !ImportPaths.isSafeRelativePath(relativePath) else { return nil }
        return unsafePathText
    }

    /// A virtual copy's line when its master was imported offline by that choice (its master's stored report says so).
    public static func copyNotConnectedLine(masterReport: LightroomPhotoReport?) -> String? {
        masterReport?.notes.contains(LightroomResumeText.offlineByChoice) == true ? LightroomResumeText.copyOfflineByChoice : nil
    }
}
