import Foundation
import Testing
import PhotoDomain

@Suite("BuildIdentity")
struct BuildIdentityTests {
    static let sample = BuildIdentity(
        productName: "TruongRoom",
        bundleIdentifier: "app.truongroom.TruongRoom",
        appVersion: "0.1.0",
        buildNumber: "1",
        gitCommit: "0123456789abcdef0123456789abcdef01234567",
        gitTreeState: "clean",
        configuration: "Release",
        sdkName: "macosx27.0",
        sdkBuild: "26A5000",
        xcodeVersion: "2700",
        xcodeBuild: "27A266a",
        osVersion: "27.0.1",
        osBuild: "26A434",
        hardwareModel: "Mac14,15",
        architecture: "arm64"
    )

    @Test("Canonical JSON has sorted keys and is byte-stable")
    func canonicalJSONIsSortedAndStable() throws {
        let first = try Self.sample.canonicalJSON()
        let second = try Self.sample.canonicalJSON()
        #expect(first == second)

        let object = try #require(try JSONSerialization.jsonObject(with: first) as? [String: String])
        #expect(object.count == 15)
        let text = try #require(String(data: first, encoding: .utf8))
        let keysInOrder = object.keys.sorted().map { "\"\($0)\"" }
        var cursor = text.startIndex
        for key in keysInOrder {
            let found = try #require(text.range(of: key, range: cursor..<text.endIndex), "key \(key) out of order")
            cursor = found.upperBound
        }
    }

    @Test("Round-trips through JSON")
    func roundTrip() throws {
        let data = try Self.sample.canonicalJSON()
        let decoded = try JSONDecoder().decode(BuildIdentity.self, from: data)
        #expect(decoded == Self.sample)
    }

    @Test("Short commit is 12 characters, unknown stays unknown")
    func shortCommit() {
        #expect(Self.sample.shortCommit == "0123456789ab")
        var unknown = Self.sample
        unknown.gitCommit = BuildIdentity.unknown
        #expect(unknown.shortCommit == BuildIdentity.unknown)
        unknown.gitCommit = ""
        #expect(unknown.shortCommit == BuildIdentity.unknown)
    }
}
