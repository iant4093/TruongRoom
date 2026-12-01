import Foundation

/// A file the transport saved: where, how many bytes, and its SHA-256 (lowercase hex) computed while it was written.
public struct UpdateDownload: Equatable, Sendable {
    public let fileURL: URL
    public let byteCount: Int64
    public let sha256: String
    public init(fileURL: URL, byteCount: Int64, sha256: String) {
        self.fileURL = fileURL; self.byteCount = byteCount; self.sha256 = sha256
    }
}

/// The network boundary (ADR-157 item 5). The real one is AppMac/Features/Updates/UpdateTransport.swift; tests use a fake.
/// Every method throws `UpdateFailure` (or is cancelled with the task).
public protocol UpdateTransport: Sendable {
    /// One bounded GET of `url` (at most `maxBytes`), no redirects.
    func fetchData(from url: URL, maxBytes: Int) async throws -> Data
    /// Streams `url` to a new file in the updates folder (at most `maxBytes`; redirects only per `UpdatePolicy.isAllowedRedirect`).
    func download(from url: URL, maxBytes: Int64, progress: @escaping @Sendable (Double) -> Void) async throws -> UpdateDownload
    /// Deletes a file this transport saved.
    func discard(_ file: URL)
}

public enum UpdateState: Equatable, Sendable {
    case idle
    case checking
    case upToDate(String)
    case checkFailed(UpdateFailure)
    case available(UpdateRelease)
    case downloading(UpdateRelease, Double)
    case verifying(UpdateRelease)
    case downloadFailed(UpdateRelease, UpdateFailure)
    case ready(UpdateRelease, URL)
}

/// The state machine behind "Check for Updates…". Never installs anything: `ready` only names a verified disk image.
@MainActor
public final class UpdateFlow {
    public private(set) var state: UpdateState = .idle { didSet { onChange?(state) } }
    public var onChange: ((UpdateState) -> Void)?

    private let transport: UpdateTransport
    private let runningVersion: String
    private let runningBuild: String
    private var task: Task<Void, Never>?

    public init(transport: UpdateTransport, runningVersion: String, runningBuild: String) {
        self.transport = transport; self.runningVersion = runningVersion; self.runningBuild = runningBuild
    }

    public var isBusy: Bool {
        switch state {
        case .checking, .downloading, .verifying: true
        default: false
        }
    }

    public func check() {
        guard !isBusy else { return }
        state = .checking
        task = Task { [transport, runningVersion, runningBuild] in
            let result: UpdateState
            do {
                let data = try await transport.fetchData(from: UpdatePolicy.latestReleaseURL, maxBytes: UpdatePolicy.maximumReleaseBytes)
                switch UpdatePolicy.parseRelease(data) {
                case .failure(let failure): result = .checkFailed(failure)
                case .success(let release):
                    result = UpdatePolicy.isNewer(release, runningVersion: runningVersion, runningBuild: runningBuild)
                        ? .available(release) : .upToDate(runningVersion)
                }
            } catch is CancellationError { result = .idle } catch {
                result = .checkFailed((error as? UpdateFailure) ?? .offline)
            }
            guard !Task.isCancelled else { self.finish(.idle); return }
            self.finish(result)
        }
    }

    public func startDownload() {
        guard case .available(let release) = state, !isBusy else { return }
        run(release)
    }

    /// After a failed download: try again.
    public func retryDownload() {
        guard case .downloadFailed(let release, _) = state else { return }
        run(release)
    }

    /// Stops a check or download. A partial file is deleted by the transport; nothing else changes.
    public func cancel() {
        task?.cancel()
        if case .checking = state { state = .idle }
    }

    private func finish(_ result: UpdateState) {
        task = nil
        state = result
    }

    private func run(_ release: UpdateRelease) {
        state = .downloading(release, 0)
        task = Task { [transport] in
            var saved: URL?
            do {
                guard release.imageSize <= UpdatePolicy.maximumImageBytes else { throw UpdateFailure.tooLarge }
                let sums = try await transport.fetchData(from: release.checksumsURL, maxBytes: UpdatePolicy.maximumChecksumBytes)
                let expected = try UpdatePolicy.checksum(for: UpdatePolicy.imageName, in: sums).get()
                let download = try await transport.download(from: release.imageURL, maxBytes: UpdatePolicy.maximumImageBytes) { fraction in
                    Task { @MainActor in self.progress(fraction, release) }
                }
                saved = download.fileURL
                self.setVerifying(release)
                guard download.byteCount <= UpdatePolicy.maximumImageBytes else { throw UpdateFailure.tooLarge }
                guard download.sha256 == expected else { throw UpdateFailure.checksumMismatch }
                guard !Task.isCancelled else { throw CancellationError() }
                self.finish(.ready(release, download.fileURL))
            } catch {
                if let saved { transport.discard(saved) }
                if error is CancellationError || (error as? UpdateFailure) == .cancelled {
                    self.finish(.available(release))
                } else {
                    self.finish(.downloadFailed(release, (error as? UpdateFailure) ?? .offline))
                }
            }
        }
    }

    private func progress(_ fraction: Double, _ release: UpdateRelease) {
        if case .downloading = state { state = .downloading(release, min(max(fraction, 0), 1)) }
    }

    private func setVerifying(_ release: UpdateRelease) {
        if case .downloading = state { state = .verifying(release) }
    }
}
