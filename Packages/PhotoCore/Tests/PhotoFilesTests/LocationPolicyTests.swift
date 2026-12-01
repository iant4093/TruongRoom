import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoFiles

/// F1 (brief section 6): the writable-location policy over injected facts, plus the real
/// facts of the internal APFS TestWork folder. Real network/iCloud/File Provider refusal is
/// NOT RUN (no share is available, and test data must never be uploaded to the user's iCloud).
@Suite("Catalog location policy")
struct LocationPolicyTests {
    let policy = CatalogLocationPolicy(realHomeDirectory: URL(fileURLWithPath: "/Users/tester", isDirectory: true))

    static let internalAPFS = VolumeFacts(
        volumeIsLocal: true, volumeIsInternal: true, volumeIsRemovable: false, volumeIsEjectable: false,
        volumeIsReadOnly: false, fileSystemType: "apfs", mountIsLocal: true, mountIsReadOnly: false,
        isUbiquitousItem: false, isUnderCloudStorageRoot: false
    )

    private func verdict(_ change: (inout VolumeFacts) -> Void, _ intent: CatalogLocationIntent = .createWritable) -> LocationAssessment.Verdict {
        var facts = Self.internalAPFS
        change(&facts)
        return policy.evaluate(facts, intent: intent).verdict
    }

    @Test("Internal local APFS is allowed for every intent")
    func internalAPFSAllowed() {
        #expect(verdict({ _ in }) == .allowed)
        #expect(verdict({ _ in }, .openWritable) == .allowed)
        #expect(verdict({ _ in }, .openReadOnly) == .allowed)
    }

    @Test("Network volumes are refused, even read-only (WAL needs one host)")
    func network() {
        #expect(verdict({ $0.volumeIsLocal = false }) == .refused(.network))
        #expect(verdict({ $0.mountIsLocal = false }) == .refused(.network))
        #expect(verdict({ $0.volumeIsLocal = false }, .openReadOnly) == .refused(.network))
        #expect(verdict({ $0.volumeIsLocal = nil; $0.mountIsLocal = nil }) == .refused(.network))
    }

    @Test("iCloud and File Provider locations are refused for writable catalogs")
    func cloud() {
        #expect(verdict({ $0.isUbiquitousItem = true }) == .refused(.cloudSynced))
        #expect(verdict({ $0.isUnderCloudStorageRoot = true }) == .refused(.cloudSynced))
        #expect(verdict({ $0.isUbiquitousItem = true }, .openWritable) == .refused(.cloudSynced))
        #expect(verdict({ $0.isUbiquitousItem = true }, .openReadOnly) == .allowed)
    }

    @Test("External, removable, ejectable or unreported volumes are refused")
    func external() {
        #expect(verdict({ $0.volumeIsInternal = false }) == .refused(.externalVolume))
        #expect(verdict({ $0.volumeIsRemovable = true }) == .refused(.externalVolume))
        #expect(verdict({ $0.volumeIsEjectable = true }) == .refused(.externalVolume))
        #expect(verdict({ $0.volumeIsInternal = nil }) == .refused(.externalVolume))
    }

    @Test("Non-APFS internal volumes are unqualified")
    func filesystem() {
        #expect(verdict({ $0.fileSystemType = "hfs" }) == .refused(.unqualifiedFilesystem))
        #expect(verdict({ $0.fileSystemType = nil }) == .refused(.unqualifiedFilesystem))
    }

    @Test("Read-only volumes allow read-only access only")
    func readOnlyVolume() {
        #expect(verdict({ $0.volumeIsReadOnly = true }) == .refused(.readOnlyVolume))
        #expect(verdict({ $0.mountIsReadOnly = true }, .openWritable) == .readOnlyOnly(.readOnlyVolume))
        #expect(verdict({ $0.volumeIsReadOnly = true }, .openReadOnly) == .allowed)
    }

    @Test("Unverifiable checks are stated in every assessment")
    func unverifiedChecksStated() {
        let assessment = policy.evaluate(Self.internalAPFS, intent: .createWritable)
        #expect(assessment.unverifiedChecks.count >= 2)
        #expect(assessment.facts["fileSystemType"] == "apfs")
        #expect(!assessment.facts.values.contains { $0.contains("/") }, "facts carry no paths")
    }

    @Test("Cloud storage roots are recognized under the real home, not HOME")
    func cloudRoots() throws {
        let workspace = try TestWorkspace("cloudroot")
        defer { workspace.remove() }
        let fakeHome = workspace.url("home", directory: true)
        let cloud = fakeHome.appending(path: "Library/CloudStorage/Provider-Account", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        let rooted = CatalogLocationPolicy(realHomeDirectory: fakeHome)
        let assessment = try rooted.assess(cloud.appending(path: "New.trcat", directoryHint: .isDirectory), intent: .createWritable)
        #expect(assessment.verdict == .refused(.cloudSynced))
    }

    @Test("The real internal APFS TestWork folder qualifies (observed facts)")
    func realTestWorkQualifies() throws {
        let workspace = try TestWorkspace("real-facts")
        defer { workspace.remove() }
        let assessment = try CatalogLocationPolicy().assess(workspace.url("New.trcat", directory: true), intent: .createWritable)
        #expect(assessment.verdict == .allowed, "facts: \(assessment.facts)")
        #expect(assessment.facts["fileSystemType"] == "apfs")
        #expect(assessment.facts["volumeIsInternal"] == "true")
    }
}
