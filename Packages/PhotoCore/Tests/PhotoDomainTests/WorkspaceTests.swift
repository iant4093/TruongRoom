import Testing
import PhotoDomain

@Suite("Workspace")
struct WorkspaceTests {
    @Test("Exactly Library, Develop and Export, in switcher order")
    func primaryWorkspacesOnly() {
        #expect(Workspace.allCases == [.library, .develop, .export])
        #expect(Workspace.allCases.map(\.position) == [0, 1, 2])
    }

    @Test("Excluded workspaces have no identifier (ADR-017/032/033)")
    func excludedWorkspacesAreAbsent() {
        let excluded = ["map", "book", "slideshow", "print", "web", "cull", "culling", "lensblur", "generative"]
        for name in excluded {
            #expect(Workspace(rawValue: name) == nil, "\(name) must not be a workspace")
        }
    }

    @Test("Persisted identifiers are stable")
    func identifiersAreStable() {
        #expect(Workspace.library.identifier == "library")
        #expect(Workspace.develop.identifier == "develop")
        #expect(Workspace.export.identifier == "export")
    }

    @Test("Position round-trips and rejects out-of-range values", arguments: [-1, 3, 99])
    func positionBounds(invalid: Int) {
        for workspace in Workspace.allCases {
            #expect(Workspace(position: workspace.position) == workspace)
        }
        #expect(Workspace(position: invalid) == nil)
    }
}
