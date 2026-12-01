/// The strict reader of the app-wide camera defaults `Application Support/TruongRoom/CameraDefaults.json`,
/// format 1 (S18b; S18 brief section 3.3). The file is written by PhotoDomain's
/// `CameraDefaults.encoded()` (sorted keys, no whitespace) and read at launch, so it is parsed like
/// every other on-disk input (document 26 GAP-26): bounded, typed failures, never a partial
/// result. A file that fails here means **camera defaults are off** with a visible notice; it is
/// never a crash and never a guess (test U-5).
///
///     version    1 (another positive integer: unsupported)
///     defaults   array (≤ 256) of {lookID: look id | null, make, model: 1…256 bytes, not blank,
///                no character below U+0020}; a camera (make and model, compared as written
///                after trimming) appears at most once
///
/// Strict JSON; at most 128 KiB, depth 4, 2,000 values. No file path can appear.
public struct ParsedCameraDefault: Sendable, Hashable {
    public let make: String
    public let model: String
    public let lookID: String?
}

public struct ParsedCameraDefaults: Sendable, Hashable {
    public let defaults: [ParsedCameraDefault]
}

public enum CameraDefaultsDocumentParser {
    public static let formatVersion: Int64 = 1
    public static let maximumEntries = 256
    public static let limits = StrictJSONLimits(maximumBytes: 128 * 1024, maximumDepth: 4, maximumValues: 2_000, maximumNumberLength: 16)

    public static func parse(_ bytes: [UInt8]) throws(ParseFailure) -> ParsedCameraDefaults {
        guard case .object(let root) = try StrictJSON.parse(bytes, limits: limits) else {
            throw ParseFailure(.malformed, "camera defaults: not a JSON object")
        }
        guard case .number(let versionNumber)? = root["version"], let version = versionNumber.int64, version >= 1 else {
            throw ParseFailure(.malformed, "camera defaults: version is not a positive integer")
        }
        guard version == formatVersion else {
            throw ParseFailure(.unsupported, "camera defaults: format version \(version); this build reads \(formatVersion)")
        }
        guard Set(root.keys) == ["defaults", "version"] else { throw ParseFailure(.malformed, "camera defaults: unexpected keys") }
        guard case .array(let elements)? = root["defaults"] else { throw ParseFailure(.malformed, "camera defaults: defaults is not an array") }
        guard elements.count <= maximumEntries else { throw ParseFailure(.limitExceeded, "camera defaults: more than \(maximumEntries) cameras") }
        var defaults: [ParsedCameraDefault] = []
        for element in elements {
            guard case .object(let entry) = element, Set(entry.keys) == ["lookID", "make", "model"] else {
                throw ParseFailure(.malformed, "camera defaults: an entry does not have exactly lookID, make and model")
            }
            let make = try cameraText(entry["make"]), model = try cameraText(entry["model"])
            let lookID: String?
            switch entry["lookID"] {
            case .null?: lookID = nil
            case .string(let id)? where CameraLookFileParser.isLookID(id): lookID = id
            default: throw ParseFailure(.malformed, "camera defaults: lookID is not a look id or null")
            }
            defaults.append(ParsedCameraDefault(make: make, model: model, lookID: lookID))
        }
        return ParsedCameraDefaults(defaults: defaults)
    }

    private static func cameraText(_ value: StrictJSONValue?) throws(ParseFailure) -> String {
        guard case .string(let text)? = value, text.utf8.count <= 256, text.unicodeScalars.allSatisfy({ $0.value >= 0x20 }),
              !text.unicodeScalars.allSatisfy({ $0 == " " })
        else { throw ParseFailure(.malformed, "camera defaults: a camera make or model is blank, too long or has a control character") }
        return text
    }
}
