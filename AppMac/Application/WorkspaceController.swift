import Foundation
import Observation
import PhotoApplication
import PhotoDomain

/// Persists the active workspace as per-window UI state (document 33), independent of any
/// catalog or image recipe. Stored in the app's own sandboxed user defaults.
struct WorkspacePreferences {
    static let activeWorkspaceKey = "TRActiveWorkspace"

    let defaults: any PreferenceStore

    var storedIdentifier: String? { defaults.string(forKey: Self.activeWorkspaceKey) }

    func store(_ identifier: String) {
        defaults.set(identifier, forKey: Self.activeWorkspaceKey)
    }
}

/// Main-actor presentation state for the active workspace. Wraps the
/// ``WorkspaceNavigator`` state machine and persists every change immediately.
@MainActor
@Observable
final class WorkspaceController {
    private(set) var navigator: WorkspaceNavigator
    @ObservationIgnored private let preferences: WorkspacePreferences
    @ObservationIgnored private var observers: [(WorkspaceSwitch) -> Void] = []

    var active: Workspace { navigator.active }

    init(preferences: WorkspacePreferences) {
        self.preferences = preferences
        self.navigator = WorkspaceNavigator(restoringIdentifier: preferences.storedIdentifier)
    }

    /// Switches the visible workspace only. No job, render or inference is started.
    @discardableResult
    func activate(_ workspace: Workspace, source: WorkspaceSwitchSource) -> WorkspaceSwitch {
        let change = navigator.activate(workspace, source: source)
        preferences.store(navigator.persistedIdentifier)
        for observer in observers { observer(change) }
        return change
    }

    /// Registers a main-actor callback for every switch request (AppKit toolbar/menu sync).
    func addObserver(_ observer: @escaping (WorkspaceSwitch) -> Void) {
        observers.append(observer)
    }
}
