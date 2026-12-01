import Foundation

/// The OS build that owns RAW decoding (`sysctl kern.osversion`, for example "26A434").
/// macOS updates can change CIRAWFilter output without changing the decoder version
/// (document 05), so every decode configuration and cache key records it (D4-2).
public enum OSRawIdentity {
    public static let current: String = {
        var size = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.osversion", &buffer, &size, nil, 0) == 0 else { return "unknown" }
        let length = buffer.firstIndex(of: 0) ?? buffer.count
        return String(decoding: buffer[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }()

    /// "macOS 27.0.1" for user-facing unsupported-RAW text.
    public static let productVersionText: String = {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(version.majorVersion).\(version.minorVersion)"
            + (version.patchVersion > 0 ? ".\(version.patchVersion)" : "")
    }()
}
