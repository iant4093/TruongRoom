import Testing
import PhotoApplication
import PhotoDomain

@Suite("WorkspaceNavigator")
struct WorkspaceNavigatorTests {
    @Test("First launch opens Library")
    func defaultIsLibrary() {
        #expect(WorkspaceNavigator().active == .library)
        #expect(WorkspaceNavigator(restoringIdentifier: nil).active == .library)
    }

    @Test("Restores every stored workspace", arguments: Workspace.allCases)
    func restoresStoredWorkspace(workspace: Workspace) {
        let restored = WorkspaceNavigator(restoringIdentifier: workspace.identifier)
        #expect(restored.active == workspace)
        #expect(restored.persistedIdentifier == workspace.identifier)
    }

    @Test("Unknown or excluded stored values fall back to Library",
          arguments: ["", "print", "slideshow", "Develop", "develop ", "map", "web"])
    func unknownValuesFallBack(stored: String) {
        #expect(WorkspaceNavigator(restoringIdentifier: stored).active == .library)
    }

    @Test("Activation reports the transition and updates the persisted value")
    func activationTransitions() {
        var navigator = WorkspaceNavigator()
        let toDevelop = navigator.activate(.develop, source: .keyboardShortcut)
        #expect(toDevelop.from == .library)
        #expect(toDevelop.to == .develop)
        #expect(toDevelop.source == .keyboardShortcut)
        #expect(toDevelop.changedWorkspace)
        #expect(navigator.persistedIdentifier == "develop")

        let again = navigator.activate(.develop, source: .switcher)
        #expect(!again.changedWorkspace)

        let toExport = navigator.activate(.export, source: .menuCommand)
        #expect(toExport.from == .develop)
        #expect(navigator.active == .export)

        // Persist-then-restore round trip, as across a relaunch.
        let relaunched = WorkspaceNavigator(restoringIdentifier: navigator.persistedIdentifier)
        #expect(relaunched.active == .export)
    }
}
