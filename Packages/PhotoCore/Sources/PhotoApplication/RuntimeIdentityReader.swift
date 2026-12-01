import Foundation
import PhotoDomain

/// Builds a ``BuildIdentity`` from a bundle's Info.plist values and the running host.
///
/// The composition root passes `Bundle.main.infoDictionary`; tests pass fixed dictionaries.
/// Missing or unexpanded values (for example a literal `$(TR_GIT_COMMIT)`) become
/// ``BuildIdentity/unknown`` rather than being guessed.
public enum RuntimeIdentityReader {
    /// Info.plist keys written by the app target (AppMac/Resources/Info.plist).
    public enum InfoKey {
        public static let gitCommit = "TRGitCommit"
        public static let gitTreeState = "TRGitTreeState"
        public static let configuration = "TRBuildConfiguration"
    }

    public static func read(
        infoDictionary: [String: Any],
        host: HostDescription = .current()
    ) -> BuildIdentity {
        func value(_ key: String) -> String {
            guard let raw = infoDictionary[key] as? String else { return BuildIdentity.unknown }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("$(") { return BuildIdentity.unknown }
            return trimmed
        }
        return BuildIdentity(
            productName: value("CFBundleName"),
            bundleIdentifier: value("CFBundleIdentifier"),
            appVersion: value("CFBundleShortVersionString"),
            buildNumber: value("CFBundleVersion"),
            gitCommit: value(InfoKey.gitCommit),
            gitTreeState: value(InfoKey.gitTreeState),
            configuration: value(InfoKey.configuration),
            sdkName: value("DTSDKName"),
            sdkBuild: value("DTSDKBuild"),
            xcodeVersion: value("DTXcode"),
            xcodeBuild: value("DTXcodeBuild"),
            osVersion: host.osVersion,
            osBuild: host.osBuild,
            hardwareModel: host.hardwareModel,
            architecture: host.architecture
        )
    }
}

/// Facts about the running host, separated so tests can supply fixed values.
public struct HostDescription: Sendable, Hashable {
    public var osVersion: String
    public var osBuild: String
    public var hardwareModel: String
    public var architecture: String

    public init(osVersion: String, osBuild: String, hardwareModel: String, architecture: String) {
        self.osVersion = osVersion
        self.osBuild = osBuild
        self.hardwareModel = hardwareModel
        self.architecture = architecture
    }

    public static func current(processInfo: ProcessInfo = .processInfo) -> HostDescription {
        let version = processInfo.operatingSystemVersion
        var osVersion = "\(version.majorVersion).\(version.minorVersion)"
        if version.patchVersion != 0 { osVersion += ".\(version.patchVersion)" }
        return HostDescription(
            osVersion: osVersion,
            osBuild: parseOSBuild(processInfo.operatingSystemVersionString),
            hardwareModel: sysctlString("hw.model") ?? BuildIdentity.unknown,
            architecture: currentArchitecture
        )
    }

    /// Extracts `26A434` from `Version 27.0.1 (Build 26A434)`.
    public static func parseOSBuild(_ versionString: String) -> String {
        guard let range = versionString.range(of: "Build ") else { return BuildIdentity.unknown }
        let tail = versionString[range.upperBound...]
        let build = tail.prefix { $0.isLetter || $0.isNumber }
        return build.isEmpty ? BuildIdentity.unknown : String(build)
    }

    private static var currentArchitecture: String {
        #if arch(arm64)
        "arm64"
        #elseif arch(x86_64)
        "x86_64"
        #else
        BuildIdentity.unknown
        #endif
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let text = String(decoding: bytes, as: UTF8.self)
        return text.isEmpty ? nil : text
    }
}
