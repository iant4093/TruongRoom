import Foundation
import Testing
@testable import PhotoDomain

@Suite("ADR-157 update policy")
struct ADR157UpdatePolicyTests {
    static func releaseJSON(tag: String = "v0.1.9", html: String = "https://github.com/iant4093/TruongRoom/releases/tag/v0.1.9",
                            body: String? = "Notes", assets: [(String, Int64, String)]? = nil) -> Data {
        let list = assets ?? [
            ("TruongRoom-macOS.dmg", 1000, "https://github.com/iant4093/TruongRoom/releases/download/v0.1.9/TruongRoom-macOS.dmg"),
            ("SHA256SUMS", 90, "https://github.com/iant4093/TruongRoom/releases/download/v0.1.9/SHA256SUMS"),
        ]
        let items = list.map { "{\"name\":\"\($0.0)\",\"size\":\($0.1),\"browser_download_url\":\"\($0.2)\"}" }.joined(separator: ",")
        let bodyJSON = body.map { "\"\($0)\"" } ?? "null"
        return Data("{\"tag_name\":\"\(tag)\",\"html_url\":\"\(html)\",\"body\":\(bodyJSON),\"assets\":[\(items)]}".utf8)
    }

    @Test func goodReleaseParses() throws {
        let release = try UpdatePolicy.parseRelease(Self.releaseJSON()).get()
        #expect(release.version == UpdateVersion(major: 0, minor: 1, number: 9))
        #expect(release.imageSize == 1000)
        #expect(release.notes == "Notes")
    }

    @Test(arguments: ["0.1.9", "v0.1", "v0.1.9.1", "v0.1.x", "V0.1.9", "v-1.1.1", "v0.1.9-beta", "v0..1", "v"])
    func badTagsAreRejected(tag: String) {
        #expect(throws: UpdateFailure.malformedRelease) { try UpdatePolicy.parseRelease(Self.releaseJSON(tag: tag)).get() }
    }

    @Test func badAddressesAndAssetsAreRejected() {
        let ok = "https://github.com/iant4093/TruongRoom/releases/download/v0.1.9/"
        let cases: [Data] = [
            Self.releaseJSON(html: "http://github.com/x"),
            Self.releaseJSON(html: "https://evil.example/x"),
            Self.releaseJSON(html: "https://github.com.evil.example/x"),
            Self.releaseJSON(assets: [("TruongRoom-macOS.dmg", 10, "https://evil.example/a"), ("SHA256SUMS", 9, ok + "SHA256SUMS")]),
            Self.releaseJSON(assets: [("TruongRoom-macOS.dmg", 10, "http://github.com/a"), ("SHA256SUMS", 9, ok + "SHA256SUMS")]),
            Self.releaseJSON(assets: [("TruongRoom-macOS.dmg", 10, ok + "a")]),
            Self.releaseJSON(assets: [("TruongRoom-macOS.dmg", 10, ok + "a"), ("TruongRoom-macOS.dmg", 10, ok + "b"), ("SHA256SUMS", 9, ok + "s")]),
            Self.releaseJSON(assets: [("TruongRoom-macOS.dmg", 0, ok + "a"), ("SHA256SUMS", 9, ok + "s")]),
            Data("not json".utf8), Data("{}".utf8), Data(),
        ]
        for data in cases {
            #expect(throws: UpdateFailure.malformedRelease) { try UpdatePolicy.parseRelease(data).get() }
        }
    }

    @Test func oversizedBodyIsRejectedBeforeDecoding() {
        let big = Data(count: UpdatePolicy.maximumReleaseBytes + 1)
        #expect(throws: UpdateFailure.tooLarge) { try UpdatePolicy.parseRelease(big).get() }
    }

    @Test func notesArePlainAndCapped() {
        let text = "a\u{0007}b\u{202E}c\nd" + String(repeating: "x", count: 5000)
        let notes = UpdatePolicy.plainNotes(text)
        #expect(notes.hasPrefix("abc\nd"))
        #expect(notes.count == UpdatePolicy.maximumNotesCharacters + 1)
    }

    @Test func hostAllowlist() {
        func u(_ s: String) -> URL { URL(string: s)! }
        #expect(UpdatePolicy.isAllowedRedirect(u("https://objects.githubusercontent.com/a")))
        #expect(UpdatePolicy.isAllowedRedirect(u("https://release-assets.githubusercontent.com/a")))
        #expect(UpdatePolicy.isAllowedRedirect(u("https://github.com/a")))
        #expect(!UpdatePolicy.isAllowedRedirect(u("http://github.com/a")))
        #expect(!UpdatePolicy.isAllowedRedirect(u("https://evil.example/a")))
        #expect(!UpdatePolicy.isAllowedRedirect(u("https://github.com.evil.example/a")))
        #expect(!UpdatePolicy.isAllowedRedirect(u("https://user@github.com/a")))
        #expect(!UpdatePolicy.isAllowedRedirect(u("https://github.com:8443/a")))
        #expect(!UpdatePolicy.isAllowedRedirect(u("https://api.github.com/a")))
        #expect(!UpdatePolicy.isAllowedAssetURL(u("https://objects.githubusercontent.com/a")))
        #expect(UpdatePolicy.isAllowedAssetURL(u("https://github.com/a")))
    }

    @Test func versionComparison() throws {
        let release = try UpdatePolicy.parseRelease(Self.releaseJSON(tag: "v0.1.9")).get()
        #expect(UpdatePolicy.isNewer(release, runningVersion: "0.1.8", runningBuild: "8"))
        #expect(UpdatePolicy.isNewer(release, runningVersion: "0.1.0", runningBuild: "1"))
        #expect(!UpdatePolicy.isNewer(release, runningVersion: "0.1.9", runningBuild: "9"))
        #expect(!UpdatePolicy.isNewer(release, runningVersion: "0.2.0", runningBuild: "1"))
        #expect(!UpdatePolicy.isNewer(release, runningVersion: "0.1.8", runningBuild: "9"), "build number must be lower too")
        #expect(!UpdatePolicy.isNewer(release, runningVersion: "garbage", runningBuild: "1"))
        #expect(!UpdatePolicy.isNewer(release, runningVersion: "0.1.8", runningBuild: "x"))
        #expect(UpdateVersion(versionString: "0.1.10")! > UpdateVersion(versionString: "0.1.9")!)
        #expect(UpdateVersion(versionString: "1.0.0")! > UpdateVersion(versionString: "0.9.99")!)
    }

    static let hex = String(repeating: "ab", count: 32)

    @Test func checksumParsing() throws {
        let good = Data("\(Self.hex)  TruongRoom-macOS.dmg\n".utf8)
        #expect(try UpdatePolicy.checksum(for: "TruongRoom-macOS.dmg", in: good).get() == Self.hex)
        let star = Data("\(Self.hex.uppercased()) *TruongRoom-macOS.dmg".utf8)
        #expect(try UpdatePolicy.checksum(for: "TruongRoom-macOS.dmg", in: star).get() == Self.hex)
        let other = Data("\(Self.hex)  Other.dmg\n".utf8)
        #expect(throws: UpdateFailure.checksumMissing) { try UpdatePolicy.checksum(for: "TruongRoom-macOS.dmg", in: other).get() }
        let dup = Data("\(Self.hex)  TruongRoom-macOS.dmg\n\(Self.hex)  TruongRoom-macOS.dmg\n".utf8)
        #expect(throws: UpdateFailure.checksumDuplicate) { try UpdatePolicy.checksum(for: "TruongRoom-macOS.dmg", in: dup).get() }
        for bad in ["zz\(Self.hex.dropFirst(2))  TruongRoom-macOS.dmg", "\(Self.hex) TruongRoom-macOS.dmg", "\(Self.hex)", "short  TruongRoom-macOS.dmg"] {
            #expect(throws: UpdateFailure.badResponse) { try UpdatePolicy.checksum(for: "TruongRoom-macOS.dmg", in: Data(bad.utf8)).get() }
        }
        let big = Data(count: UpdatePolicy.maximumChecksumBytes + 1)
        #expect(throws: UpdateFailure.badResponse) { try UpdatePolicy.checksum(for: "TruongRoom-macOS.dmg", in: big).get() }
    }
}
