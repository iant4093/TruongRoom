import Testing
import PhotoApplication
import PhotoDomain

@Suite("RuntimeIdentityReader")
struct RuntimeIdentityReaderTests {
    static let host = HostDescription(osVersion: "27.0.1", osBuild: "26A434", hardwareModel: "Mac14,15", architecture: "arm64")

    @Test("Reads Info.plist values and host facts")
    func readsCompleteDictionary() {
        let info: [String: Any] = [
            "CFBundleName": "TruongRoom",
            "CFBundleIdentifier": "app.truongroom.TruongRoom",
            "CFBundleShortVersionString": "0.1.0",
            "CFBundleVersion": "1",
            "TRGitCommit": "0123456789abcdef0123456789abcdef01234567",
            "TRGitTreeState": "clean",
            "TRBuildConfiguration": "Release",
            "DTSDKName": "macosx27.0",
            "DTSDKBuild": "26A5000",
            "DTXcode": "2700",
            "DTXcodeBuild": "27A266a",
        ]
        let identity = RuntimeIdentityReader.read(infoDictionary: info, host: Self.host)
        #expect(identity.bundleIdentifier == "app.truongroom.TruongRoom")
        #expect(identity.gitCommit == "0123456789abcdef0123456789abcdef01234567")
        #expect(identity.configuration == "Release")
        #expect(identity.xcodeBuild == "27A266a")
        #expect(identity.osBuild == "26A434")
        #expect(identity.hardwareModel == "Mac14,15")
    }

    @Test("Missing, empty and unexpanded values become unknown")
    func missingValuesAreUnknown() {
        let info: [String: Any] = [
            "CFBundleIdentifier": "app.truongroom.TruongRoom",
            "TRGitCommit": "$(TR_GIT_COMMIT)",
            "TRGitTreeState": "  ",
            "CFBundleVersion": 7, // wrong type
        ]
        let identity = RuntimeIdentityReader.read(infoDictionary: info, host: Self.host)
        #expect(identity.gitCommit == BuildIdentity.unknown)
        #expect(identity.gitTreeState == BuildIdentity.unknown)
        #expect(identity.buildNumber == BuildIdentity.unknown)
        #expect(identity.sdkName == BuildIdentity.unknown)
        #expect(identity.bundleIdentifier == "app.truongroom.TruongRoom")
    }

    @Test("OS build parsing", arguments: [
        ("Version 27.0.1 (Build 26A434)", "26A434"),
        ("Version 27.1 (Build 26B5040a)", "26B5040a"),
        ("Version 27.0", BuildIdentity.unknown),
        ("", BuildIdentity.unknown),
    ])
    func parsesOSBuild(input: String, expected: String) {
        #expect(HostDescription.parseOSBuild(input) == expected)
    }

    @Test("Current host reports this process's architecture and a hardware model")
    func currentHost() {
        let host = HostDescription.current()
        #expect(host.architecture == "arm64")
        #expect(host.hardwareModel != BuildIdentity.unknown)
        #expect(host.osVersion.hasPrefix("27"))
    }
}
