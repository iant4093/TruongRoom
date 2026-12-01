import Foundation

/// Runtime identity of a running app build, recorded in evidence `run.json` files
/// (document 35) and shown in the About panel.
///
/// Every field is a string so that missing information is an explicit ``unknown`` value
/// rather than an inferred default (document 35: "Use explicit unknown values").
public struct BuildIdentity: Codable, Sendable, Hashable {
    /// Marker for a value that could not be determined.
    public static let unknown = "unknown"

    public var productName: String
    public var bundleIdentifier: String
    /// CFBundleShortVersionString (semantic app version).
    public var appVersion: String
    /// CFBundleVersion (monotonic build number).
    public var buildNumber: String
    /// Full Git commit the build was made from, or ``unknown`` for IDE builds.
    public var gitCommit: String
    /// `clean`, `dirty` or ``unknown``.
    public var gitTreeState: String
    /// Build configuration, e.g. `Release`.
    public var configuration: String
    /// SDK name recorded by Xcode, e.g. `macosx27.0`.
    public var sdkName: String
    /// SDK build recorded by Xcode.
    public var sdkBuild: String
    /// Xcode version recorded by Xcode (DTXcode, e.g. `2700`).
    public var xcodeVersion: String
    /// Xcode build recorded by Xcode (DTXcodeBuild, e.g. `27A266a`).
    public var xcodeBuild: String
    /// Running OS version, e.g. `27.0.1`.
    public var osVersion: String
    /// Running OS build, e.g. `26A434`.
    public var osBuild: String
    /// Hardware model identifier, e.g. `Mac14,15`.
    public var hardwareModel: String
    /// CPU architecture of the running process, e.g. `arm64`.
    public var architecture: String

    public init(
        productName: String,
        bundleIdentifier: String,
        appVersion: String,
        buildNumber: String,
        gitCommit: String,
        gitTreeState: String,
        configuration: String,
        sdkName: String,
        sdkBuild: String,
        xcodeVersion: String,
        xcodeBuild: String,
        osVersion: String,
        osBuild: String,
        hardwareModel: String,
        architecture: String
    ) {
        self.productName = productName
        self.bundleIdentifier = bundleIdentifier
        self.appVersion = appVersion
        self.buildNumber = buildNumber
        self.gitCommit = gitCommit
        self.gitTreeState = gitTreeState
        self.configuration = configuration
        self.sdkName = sdkName
        self.sdkBuild = sdkBuild
        self.xcodeVersion = xcodeVersion
        self.xcodeBuild = xcodeBuild
        self.osVersion = osVersion
        self.osBuild = osBuild
        self.hardwareModel = hardwareModel
        self.architecture = architecture
    }

    /// First 12 characters of the commit for display, or ``unknown``.
    public var shortCommit: String {
        guard gitCommit != Self.unknown, !gitCommit.isEmpty else { return Self.unknown }
        return String(gitCommit.prefix(12))
    }

    /// Deterministic UTF-8 JSON with sorted keys (document 26, item 3).
    public func canonicalJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}
