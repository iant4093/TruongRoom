import Foundation
import PhotoDomain

/// How a workspace switch was requested. Recorded for diagnostics and later ledgers.
public enum WorkspaceSwitchSource: String, Codable, Sendable, Hashable {
    /// Plain-key shortcut such as `G` or `D`.
    case keyboardShortcut
    /// Menu command, including its key equivalent (for example ⌥⌘1 or ⌘⇧E).
    case menuCommand
    /// Click on the toolbar workspace switcher.
    case switcher
    /// Restored from the persisted value at launch.
    case restoration
}

/// Result of a workspace switch request.
public struct WorkspaceSwitch: Sendable, Hashable {
    public let from: Workspace
    public let to: Workspace
    public let source: WorkspaceSwitchSource

    /// False when the requested workspace was already active.
    public var changedWorkspace: Bool { from != to }
}

/// Active-workspace state machine.
///
/// Switching changes only the visible workspace (document 33): it has no dependency on
/// jobs, rendering or inference and therefore cannot start export or model work.
public struct WorkspaceNavigator: Sendable, Hashable {
    /// Workspace used on first launch or when the stored value is unknown.
    public static let defaultWorkspace: Workspace = .library

    public private(set) var active: Workspace

    public init(active: Workspace = WorkspaceNavigator.defaultWorkspace) {
        self.active = active
    }

    /// Restores from a persisted identifier. Unknown, empty or missing values fall back to
    /// ``defaultWorkspace``; an excluded or future workspace name never becomes active.
    public init(restoringIdentifier identifier: String?) {
        let restored = identifier.flatMap(Workspace.init(rawValue:))
        self.active = restored ?? Self.defaultWorkspace
    }

    /// Identifier to persist so the active workspace survives relaunch.
    public var persistedIdentifier: String { active.identifier }

    @discardableResult
    public mutating func activate(_ workspace: Workspace, source: WorkspaceSwitchSource) -> WorkspaceSwitch {
        let change = WorkspaceSwitch(from: active, to: workspace, source: source)
        active = workspace
        return change
    }
}
