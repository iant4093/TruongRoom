import Foundation

// ADR-157: the pure rules of the user-clicked updater. No network, no file access, no hashing here;
// `UpdateTransport` (AppMac/Features/Updates) does those and this file decides what is acceptable.

/// A release number `major.minor.number` (the CI tag is `v<major>.<minor>.<run number>`).
public struct UpdateVersion: Comparable, Hashable, Sendable {
    public let major: Int
    public let minor: Int
    public let number: Int

    public init(major: Int, minor: Int, number: Int) {
        self.major = major; self.minor = minor; self.number = number
    }

    /// `1.2.3` (the running app's CFBundleShortVersionString); exactly three non-negative decimal parts.
    public init?(versionString: String) {
        let parts = versionString.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let numbers = parts.compactMap { part -> Int? in
            guard part.count <= 9, !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            return Int(part)
        }
        guard numbers.count == 3 else { return nil }
        self.init(major: numbers[0], minor: numbers[1], number: numbers[2])
    }

    /// `v1.2.3`: a lowercase `v` and nothing else around the number.
    public init?(tag: String) {
        guard tag.hasPrefix("v") else { return nil }
        self.init(versionString: String(tag.dropFirst()))
    }

    public var text: String { "\(major).\(minor).\(number)" }

    public static func < (a: UpdateVersion, b: UpdateVersion) -> Bool {
        (a.major, a.minor, a.number) < (b.major, b.minor, b.number)
    }
}

/// Why a check or download did not complete. `userText` is what the sheet shows.
public enum UpdateFailure: Error, Equatable, Sendable {
    case offline
    case notFound
    case badResponse
    case malformedRelease
    case tooLarge
    case redirectRefused
    case checksumMissing
    case checksumDuplicate
    case checksumMismatch
    case cancelled
    case storage

    public var userText: String {
        switch self {
        case .offline: "TruongRoom could not reach GitHub. Check the network connection."
        case .notFound: "No release was found."
        case .badResponse: "GitHub answered with something TruongRoom does not accept."
        case .malformedRelease: "The latest release is not in the expected form, so TruongRoom ignored it."
        case .tooLarge: "The download is larger than TruongRoom allows, so it was stopped."
        case .redirectRefused: "The download was redirected to an address TruongRoom does not allow, so it was stopped."
        case .checksumMissing: "The release has no checksum line for the disk image, so the download was deleted."
        case .checksumDuplicate: "The release lists the disk image's checksum more than once, so the download was deleted."
        case .checksumMismatch: "The downloaded file does not match its checksum, so it was deleted."
        case .cancelled: "Cancelled."
        case .storage: "TruongRoom could not save the download."
        }
    }
}

/// What the latest-release answer says, after strict parsing.
public struct UpdateRelease: Equatable, Sendable {
    public let version: UpdateVersion
    public let pageURL: URL
    public let notes: String
    public let imageURL: URL
    public let imageSize: Int64
    public let checksumsURL: URL
}

public enum UpdatePolicy {
    public static let imageName = "TruongRoom-macOS.dmg"
    public static let checksumsName = "SHA256SUMS"
    public static let latestReleaseURL = URL(string: "https://api.github.com/repos/iant4093/TruongRoom/releases/latest")!
    public static let releasesPageURL = URL(string: "https://github.com/iant4093/TruongRoom/releases")!
    public static let userAgent = "TruongRoom"
    public static let requestTimeout: TimeInterval = 10
    public static let maximumReleaseBytes = 1 << 20
    public static let maximumChecksumBytes = 64 << 10
    public static let maximumImageBytes: Int64 = 500 << 20
    public static let maximumNotesCharacters = 4000
    /// Redirects of a download may only land on these hosts (https).
    public static let downloadHosts: Set<String> = ["github.com", "objects.githubusercontent.com", "release-assets.githubusercontent.com"]

    /// A `browser_download_url` or release page: https on github.com.
    public static func isAllowedAssetURL(_ url: URL) -> Bool {
        url.scheme == "https" && url.host(percentEncoded: false) == "github.com" && url.user == nil && url.port == nil
    }

    /// A redirect target during a download.
    public static func isAllowedRedirect(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.port == nil, let host = url.host(percentEncoded: false) else { return false }
        return downloadHosts.contains(host)
    }

    /// Newer = the tag's number tuple is greater than the running version's AND its number is greater than the running build.
    public static func isNewer(_ release: UpdateRelease, runningVersion: String, runningBuild: String) -> Bool {
        guard let running = UpdateVersion(versionString: runningVersion), let build = Int(runningBuild), build >= 0 else { return false }
        return release.version > running && release.version.number > build
    }

    // MARK: release JSON

    private struct Payload: Decodable {
        struct Asset: Decodable {
            let name: String
            let size: Int64
            let browser_download_url: String
        }
        let tag_name: String
        let html_url: String
        let body: String?
        let assets: [Asset]
    }

    /// Strict: the tag, the page address and both assets must be present and in the allowed form (each asset name exactly once).
    public static func parseRelease(_ data: Data) -> Result<UpdateRelease, UpdateFailure> {
        guard data.count <= maximumReleaseBytes else { return .failure(.tooLarge) }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data),
              let version = UpdateVersion(tag: payload.tag_name),
              let page = URL(string: payload.html_url), isAllowedAssetURL(page)
        else { return .failure(.malformedRelease) }
        let images = payload.assets.filter { $0.name == imageName }
        let sums = payload.assets.filter { $0.name == checksumsName }
        guard images.count == 1, sums.count == 1,
              let image = URL(string: images[0].browser_download_url), isAllowedAssetURL(image),
              let checksums = URL(string: sums[0].browser_download_url), isAllowedAssetURL(checksums),
              images[0].size > 0
        else { return .failure(.malformedRelease) }
        return .success(UpdateRelease(
            version: version, pageURL: page, notes: plainNotes(payload.body ?? ""),
            imageURL: image, imageSize: images[0].size, checksumsURL: checksums))
    }

    /// Plain text only (the sheet never renders markup), capped, control characters removed.
    public static func plainNotes(_ text: String) -> String {
        let cleaned = String(String.UnicodeScalarView(text.unicodeScalars.filter {
            $0 == "\n" || !($0.properties.generalCategory == .control || $0.properties.generalCategory == .format)
        }))
        if cleaned.count <= maximumNotesCharacters { return cleaned }
        return String(cleaned.prefix(maximumNotesCharacters)) + "…"
    }

    // MARK: SHA256SUMS

    /// The digest of `name`: lines of `<64 hex>  <name>` (or ` *<name>`). Exactly one line must name the file; any other
    /// malformed line, or an oversized file, fails closed.
    public static func checksum(for name: String, in data: Data) -> Result<String, UpdateFailure> {
        guard data.count <= maximumChecksumBytes, let text = String(data: data, encoding: .utf8) else { return .failure(.badResponse) }
        var found: [String] = []
        for line in text.split(whereSeparator: \.isNewline) where !line.isEmpty {
            guard line.count > 66, line.count <= 400 else { return .failure(.badResponse) }
            let digest = line.prefix(64)
            guard digest.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return .failure(.badResponse) }
            let rest = line.dropFirst(64)
            let fileName: Substring
            if rest.hasPrefix("  ") { fileName = rest.dropFirst(2) } else if rest.hasPrefix(" *") { fileName = rest.dropFirst(2) } else {
                return .failure(.badResponse)
            }
            if fileName == name { found.append(digest.lowercased()) }
        }
        switch found.count {
        case 0: return .failure(.checksumMissing)
        case 1: return .success(found[0])
        default: return .failure(.checksumDuplicate)
        }
    }
}
