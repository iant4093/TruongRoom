import CryptoKit
import Foundation
import os
import PhotoDomain

/// ADR-157: the ONLY file in the product that uses URLSession. It performs the two kinds of request the user-clicked
/// updater needs (a bounded GET and a capped download), under the rules of `UpdatePolicy`: https only, ephemeral session
/// (no cookies, cache or credentials), 10 s timeout, User-Agent "TruongRoom", redirects only to the allowed hosts.
/// Nothing here runs unless the user clicked Check for Updates… (or Download…).
struct URLSessionUpdateTransport: UpdateTransport {
    /// The sandbox container's Caches/Updates; cleared at the next launch (`clearStaleDownloads`).
    static var updatesFolder: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appending(path: "Updates", directoryHint: .isDirectory)
    }

    /// Called once at launch (no network): removes disk images an earlier run downloaded.
    static func clearStaleDownloads() {
        try? FileManager.default.removeItem(at: updatesFolder)
    }

    private final class RedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let refused = OSAllocatedUnfairLock(initialState: false)
        var wasRefused: Bool { refused.withLock { $0 } }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            guard let url = request.url, UpdatePolicy.isAllowedRedirect(url) else {
                refused.withLock { $0 = true }
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = UpdatePolicy.requestTimeout
        configuration.waitsForConnectivity = false
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        return URLSession(configuration: configuration)
    }

    private func request(_ url: URL, accept: String) throws -> URLRequest {
        guard url.scheme == "https" else { throw UpdateFailure.badResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: UpdatePolicy.requestTimeout)
        request.setValue(UpdatePolicy.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.httpShouldHandleCookies = false
        return request
    }

    /// Streams the response into `consume` in chunks; throws `UpdateFailure` for status, redirect and cap problems.
    private func stream(_ url: URL, accept: String, maxBytes: Int64, expectedLength: ((Int64) -> Void)? = nil,
                        consume: (Data) throws -> Void) async throws {
        let session = makeSession()
        defer { session.finishTasksAndInvalidate() }
        let guardian = RedirectGuard()
        do {
            let (bytes, response) = try await session.bytes(for: request(url, accept: accept), delegate: guardian)
            if guardian.wasRefused { throw UpdateFailure.redirectRefused }
            guard let http = response as? HTTPURLResponse else { throw UpdateFailure.badResponse }
            if let final = http.url, !UpdatePolicy.isAllowedRedirect(final), final.host(percentEncoded: false) != "api.github.com" {
                throw UpdateFailure.redirectRefused
            }
            switch http.statusCode {
            case 200: break
            case 404: throw UpdateFailure.notFound
            case 300..<400: throw UpdateFailure.redirectRefused
            default: throw UpdateFailure.badResponse
            }
            if response.expectedContentLength > maxBytes { throw UpdateFailure.tooLarge }
            if response.expectedContentLength > 0 { expectedLength?(response.expectedContentLength) }
            var total: Int64 = 0
            var chunk = Data()
            chunk.reserveCapacity(1 << 18)
            for try await byte in bytes {
                chunk.append(byte)
                total += 1
                if total > maxBytes { throw UpdateFailure.tooLarge }
                if chunk.count >= 1 << 18 {
                    try consume(chunk)
                    chunk.removeAll(keepingCapacity: true)
                    try Task.checkCancellation()
                }
            }
            if !chunk.isEmpty { try consume(chunk) }
        } catch let failure as UpdateFailure {
            throw failure
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError {
            if guardian.wasRefused { throw UpdateFailure.redirectRefused }
            throw error.code == .cancelled ? CancellationError() : UpdateFailure.offline
        }
    }

    func fetchData(from url: URL, maxBytes: Int) async throws -> Data {
        var data = Data()
        try await stream(url, accept: "application/vnd.github+json, application/octet-stream", maxBytes: Int64(maxBytes)) { data.append($0) }
        return data
    }

    func download(from url: URL, maxBytes: Int64, progress: @escaping @Sendable (Double) -> Void) async throws -> UpdateDownload {
        let folder = Self.updatesFolder
        let file = folder.appending(path: "TruongRoom-\(UUID().uuidString).dmg")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            guard FileManager.default.createFile(atPath: file.path(percentEncoded: false), contents: nil) else { throw UpdateFailure.storage }
        } catch { throw UpdateFailure.storage }
        let handle: FileHandle
        do { handle = try FileHandle(forWritingTo: file) } catch { throw UpdateFailure.storage }
        var hasher = SHA256()
        var written: Int64 = 0
        var expected: Int64 = 0
        do {
            try await stream(url, accept: "application/octet-stream", maxBytes: maxBytes, expectedLength: { expected = $0 }) { chunk in
                do { try handle.write(contentsOf: chunk) } catch { throw UpdateFailure.storage }
                hasher.update(data: chunk)
                written += Int64(chunk.count)
                if expected > 0 { progress(Double(written) / Double(expected)) }
            }
            try handle.close()
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: file)
            throw error
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return UpdateDownload(fileURL: file, byteCount: written, sha256: digest)
    }

    func discard(_ file: URL) {
        guard file.deletingLastPathComponent().standardizedFileURL == Self.updatesFolder.standardizedFileURL else { return }
        try? FileManager.default.removeItem(at: file)
    }
}
