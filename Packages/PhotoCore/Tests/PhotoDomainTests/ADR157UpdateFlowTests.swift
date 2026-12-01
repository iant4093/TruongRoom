import Foundation
import Testing
@testable import PhotoDomain

/// A transport that never touches the network: scripted answers, a record of calls and discards.
final class FakeUpdateTransport: UpdateTransport, @unchecked Sendable {
    private let lock = NSLock()
    var latest: Result<Data, UpdateFailure> = .success(ADR157UpdatePolicyTests.releaseJSON())
    var sums: Result<Data, UpdateFailure> = .success(Data("\(ADR157UpdatePolicyTests.hex)  TruongRoom-macOS.dmg\n".utf8))
    var image: Result<UpdateDownload, UpdateFailure> = .success(
        UpdateDownload(fileURL: URL(fileURLWithPath: "/tmp/fake.dmg"), byteCount: 1000, sha256: ADR157UpdatePolicyTests.hex))
    var hangInDownload = false
    private var _requested: [URL] = []
    private var _discarded: [URL] = []
    var requested: [URL] { lock.withLock { _requested } }
    var discarded: [URL] { lock.withLock { _discarded } }

    func fetchData(from url: URL, maxBytes: Int) async throws -> Data {
        lock.withLock { _requested.append(url) }
        return try (url == UpdatePolicy.latestReleaseURL ? latest : sums).get()
    }

    func download(from url: URL, maxBytes: Int64, progress: @escaping @Sendable (Double) -> Void) async throws -> UpdateDownload {
        lock.withLock { _requested.append(url) }
        progress(0.5)
        while hangInDownload { try await Task.sleep(for: .milliseconds(5)) }
        return try image.get()
    }

    func discard(_ file: URL) { lock.withLock { _discarded.append(file) } }
}

@MainActor
@Suite("ADR-157 update flow")
struct ADR157UpdateFlowTests {
    func settle(_ flow: UpdateFlow) async {
        for _ in 0..<400 where flow.isBusy { try? await Task.sleep(for: .milliseconds(5)) }
    }

    func make(_ transport: FakeUpdateTransport, version: String = "0.1.8", build: String = "8") -> UpdateFlow {
        UpdateFlow(transport: transport, runningVersion: version, runningBuild: build)
    }

    @Test func nothingHappensUntilTold() {
        let fake = FakeUpdateTransport()
        let flow = make(fake)
        #expect(flow.state == .idle)
        #expect(fake.requested.isEmpty)
    }

    @Test func upToDate() async {
        let fake = FakeUpdateTransport()
        let flow = make(fake, version: "0.1.9", build: "9")
        flow.check(); await settle(flow)
        #expect(flow.state == .upToDate("0.1.9"))
        #expect(fake.requested == [UpdatePolicy.latestReleaseURL])
    }

    @Test func newerThenDownloadsAndVerifies() async {
        let fake = FakeUpdateTransport()
        let flow = make(fake)
        flow.check(); await settle(flow)
        guard case .available(let release) = flow.state else { Issue.record("state \(flow.state)"); return }
        flow.startDownload(); await settle(flow)
        #expect(flow.state == .ready(release, URL(fileURLWithPath: "/tmp/fake.dmg")))
        #expect(fake.discarded.isEmpty)
        #expect(fake.requested.count == 3)
    }

    @Test(arguments: [UpdateFailure.offline, .notFound, .badResponse])
    func checkErrors(failure: UpdateFailure) async {
        let fake = FakeUpdateTransport(); fake.latest = .failure(failure)
        let flow = make(fake)
        flow.check(); await settle(flow)
        #expect(flow.state == .checkFailed(failure))
    }

    @Test func malformedReleaseIsACheckFailure() async {
        let fake = FakeUpdateTransport(); fake.latest = .success(ADR157UpdatePolicyTests.releaseJSON(tag: "latest"))
        let flow = make(fake)
        flow.check(); await settle(flow)
        #expect(flow.state == .checkFailed(.malformedRelease))
    }

    func availableFlow(_ fake: FakeUpdateTransport) async -> UpdateFlow {
        let flow = make(fake)
        flow.check(); await settle(flow)
        return flow
    }

    @Test func checksumMismatchDeletesFile() async {
        let fake = FakeUpdateTransport()
        fake.image = .success(UpdateDownload(fileURL: URL(fileURLWithPath: "/tmp/bad.dmg"), byteCount: 5, sha256: String(repeating: "00", count: 32)))
        let flow = await availableFlow(fake)
        flow.startDownload(); await settle(flow)
        guard case .downloadFailed(_, let failure) = flow.state else { Issue.record("state \(flow.state)"); return }
        #expect(failure == .checksumMismatch)
        #expect(fake.discarded == [URL(fileURLWithPath: "/tmp/bad.dmg")])
    }

    @Test func missingAndDuplicateChecksumStopBeforeTheImage() async {
        for (text, expected) in [("", UpdateFailure.checksumMissing),
                                 ("\(ADR157UpdatePolicyTests.hex)  TruongRoom-macOS.dmg\n\(ADR157UpdatePolicyTests.hex)  TruongRoom-macOS.dmg", .checksumDuplicate)] {
            let fake = FakeUpdateTransport(); fake.sums = .success(Data(text.utf8))
            let flow = await availableFlow(fake)
            flow.startDownload(); await settle(flow)
            guard case .downloadFailed(_, let failure) = flow.state else { Issue.record("state \(flow.state)"); return }
            #expect(failure == expected)
            #expect(!fake.requested.contains(where: { $0.lastPathComponent == "TruongRoom-macOS.dmg" }))
        }
    }

    @Test func sizeCapAndRedirectRefusalSurface() async {
        for failure in [UpdateFailure.tooLarge, .redirectRefused] {
            let fake = FakeUpdateTransport(); fake.image = .failure(failure)
            let flow = await availableFlow(fake)
            flow.startDownload(); await settle(flow)
            #expect({ if case .downloadFailed(_, let f) = flow.state { f == failure } else { false } }())
        }
    }

    @Test func reportedSizeOverTheCapIsRefusedWithoutDownloading() async {
        let fake = FakeUpdateTransport()
        fake.latest = .success(ADR157UpdatePolicyTests.releaseJSON(assets: [
            ("TruongRoom-macOS.dmg", UpdatePolicy.maximumImageBytes + 1, "https://github.com/iant4093/TruongRoom/releases/download/v0.1.9/TruongRoom-macOS.dmg"),
            ("SHA256SUMS", 90, "https://github.com/iant4093/TruongRoom/releases/download/v0.1.9/SHA256SUMS")]))
        let flow = await availableFlow(fake)
        flow.startDownload(); await settle(flow)
        #expect({ if case .downloadFailed(_, .tooLarge) = flow.state { true } else { false } }())
        #expect(fake.requested.count == 1)
    }

    @Test func offlineDuringDownload() async {
        let fake = FakeUpdateTransport(); fake.image = .failure(.offline)
        let flow = await availableFlow(fake)
        flow.startDownload(); await settle(flow)
        #expect({ if case .downloadFailed(_, .offline) = flow.state { true } else { false } }())
    }

    @Test func cancelReturnsToAvailableAndInstallsNothing() async {
        let fake = FakeUpdateTransport(); fake.hangInDownload = true
        let flow = await availableFlow(fake)
        flow.startDownload()
        try? await Task.sleep(for: .milliseconds(30))
        #expect(flow.isBusy)
        flow.cancel(); await settle(flow)
        #expect({ if case .available = flow.state { true } else { false } }())
    }

    @Test func cancelDuringCheck() async {
        let fake = FakeUpdateTransport()
        let flow = make(fake)
        flow.check(); flow.cancel(); await settle(flow)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(flow.state == .idle)
    }
}
