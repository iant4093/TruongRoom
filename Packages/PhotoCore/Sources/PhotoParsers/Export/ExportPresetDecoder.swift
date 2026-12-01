import Foundation

/// The strict decoder of export preset files, `<uuid>.trexport.json` (S21 brief 5.1; ADR-052
/// item 3: presets are global files). It reads untrusted bytes (a file anyone can edit) and
/// returns their typed content or a ``ParseFailure``; PhotoCatalog's `StrictExportPresetCodec`
/// maps the result to Domain values, where `ExportSettings.validate()` judges combinations (so a
/// crafted file asking for JPEG XL effort 9 is refused before any encoder exists).
///
/// Preset schema 1, sorted keys, at most ``maximumBytes`` bytes:
///
///     {"destination":{"folder":null|{"bookmark":<base64>,"name":<string>},
///                     "mode":"specific|sameAsOriginal|chooseLater","subfolder":null|<string>},
///      "group":null|<string>,"id":<lowercase uuid>,"name":<string>,
///      "naming":{"custom":null|<string>,"start":0…999999999,"template":<string>,"templateVersion":1|2},
///      "schema":1,"settings":<export settings schema 2>}
///
/// Settings schema 2 (written by `ExportSettings`):
///
///     {"bitDepth":n,"colorSpace":s,"effort":n|null,"format":s,"lossless":b,
///      "metadata":{"excludeLocation":b,"keywords":b,"policy":s,"ratingLabel":b[,"removePersonInfo":false]},"quality":n|null,
///      "resize":{"a":n|null,"b":n|null,"dontEnlarge":b,"mode":s,"ppi":n,"unit":s},"schema":2,
///      "sharpening":{"amount":s,"medium":s},"tiffCompression":s|null,
///      "watermark":null|{"assetSHA256":hex|null,"id":s,"spec":<watermark spec v1>,"specHash":hex}}
///
/// Rules: exact key sets at every level (missing or extra keys are `malformed`); a preset schema
/// or settings schema above the supported one is `unsupported` (listed as "couldn't be read",
/// never rewritten); enumerations stay strings here (a name this build does not know is judged by
/// the mapping as `unsupported`, a newer build's value); a `specific` destination may carry a
/// folder, the other modes never do; the template is parsed by ``FilenameTemplateParser``. The
/// watermark object is S21c's reference (S21 brief 5.2): the id, the frozen spec (read by
/// ``WatermarkFileDecoder/spec(_:)``, the same strict reader as watermark files), its hash and the
/// image asset's hash. Batch B1-D: S21d had S21a's shape without `spec`, which S21c added.
public struct ParsedExportPreset: Sendable, Hashable {
    public let schema: Int
    public let id: String
    public let name: String
    public let group: String?
    public let destination: ParsedPresetDestination
    public let naming: ParsedPresetNaming
    public let settings: ParsedExportSettings
}

public struct ParsedPresetDestination: Sendable, Hashable {
    public let mode: String
    public let folderBookmark: [UInt8]?
    public let folderName: String?
    public let subfolder: String?
}

public struct ParsedPresetNaming: Sendable, Hashable {
    public let template: ParsedFilenameTemplate
    /// The template exactly as stored (its canonical text is checked by the mapping).
    public let templateText: String
    public let custom: String?
    public let start: Int
}

public struct ParsedExportSettings: Sendable, Hashable {
    public struct Resize: Sendable, Hashable {
        public let mode: String
        /// Exact number text (Decimal in Domain).
        public let a: String?
        public let b: String?
        public let unit: String
        public let dontEnlarge: Bool
        public let ppi: Int64
    }

    public struct Metadata: Sendable, Hashable {
        public let policy: String
        public let keywords: Bool
        public let ratingLabel: Bool
        public let excludeLocation: Bool
        /// S21e: false only when the key is present (it is written only as `false`); a preset
        /// without the key, which is every preset written before the field existed, removes person info.
        public let removePersonInfo: Bool
    }

    public struct Sharpening: Sendable, Hashable {
        public let medium: String
        public let amount: String
    }

    public struct Watermark: Sendable, Hashable {
        public let id: String
        public let specHash: String
        public let spec: ParsedWatermarkSpec
        public let assetSHA256: String?
    }

    public let schema: Int
    public let format: String
    public let bitDepth: Int64
    public let colorSpace: String
    public let quality: Int64?
    public let lossless: Bool
    public let effort: Int64?
    public let tiffCompression: String?
    public let resize: Resize
    public let sharpening: Sharpening
    public let metadata: Metadata
    public let watermark: Watermark?
}

public enum ExportPresetDecoder {
    public static let supportedSchema: Int64 = 1
    public static let supportedSettingsSchema: Int64 = 2
    /// S21 brief 5.1: a preset file is at most 256 KiB.
    public static let maximumBytes = 256 * 1024
    public static let limits = StrictJSONLimits(maximumBytes: maximumBytes, maximumDepth: 8, maximumValues: 256, maximumNumberLength: 32)
    /// A preset or group name: 1…256 UTF-8 bytes, no control characters.
    public static let maximumNameBytes = 256
    /// Folder names, subfolders and custom text are file-name sized.
    public static let maximumComponentBytes = 255
    /// A security-scoped bookmark is at most 64 KiB (the `output_roots.bookmark` bound).
    public static let maximumBookmarkBytes = 65_536
    public static let maximumStart: Int64 = 999_999_999

    public static let topLevelKeys: Set<String> = ["destination", "group", "id", "name", "naming", "schema", "settings"]
    public static let destinationKeys: Set<String> = ["folder", "mode", "subfolder"]
    public static let folderKeys: Set<String> = ["bookmark", "name"]
    public static let namingKeys: Set<String> = ["custom", "start", "template", "templateVersion"]
    public static let settingsKeys: Set<String> = [
        "bitDepth", "colorSpace", "effort", "format", "lossless", "metadata", "quality", "resize", "schema", "sharpening",
        "tiffCompression", "watermark",
    ]
    public static let metadataKeys: Set<String> = ["excludeLocation", "keywords", "policy", "ratingLabel"]
    /// S21e: the one optional key of `metadata`. Its only stored value is `false` ("write people's
    /// names"); absent means person info is removed, so one choice has one canonical form.
    public static let removePersonInfoKey = "removePersonInfo"
    public static let resizeKeys: Set<String> = ["a", "b", "dontEnlarge", "mode", "ppi", "unit"]
    public static let sharpeningKeys: Set<String> = ["amount", "medium"]
    public static let watermarkKeys: Set<String> = ["assetSHA256", "id", "spec", "specHash"]
    public static let destinationModes: Set<String> = ["specific", "sameAsOriginal", "chooseLater"]

    public static func decode(_ bytes: [UInt8]) throws(ParseFailure) -> ParsedExportPreset {
        let document = try StrictJSON.parse(bytes, limits: limits)
        guard case .object(let root) = document else { throw ParseFailure(.malformed, "a preset must be a JSON object") }
        // The schema first, so a newer file is "unsupported" even when its keys differ.
        guard root.keys.contains("schema") else { throw ParseFailure(.malformed, "a preset has no schema") }
        let schema = try integer(root["schema"], context: "schema")
        guard schema >= 1 else { throw ParseFailure(.malformed, "schema must be at least 1") }
        guard schema == supportedSchema else {
            throw ParseFailure(.unsupported, "preset schema \(schema) is not supported (this build reads 1)")
        }
        try RecipeDecoder.requireKeys(root, topLevelKeys, context: "preset")
        guard case .string(let id) = root["id"], RecipeDecoder.isLowercaseUUID(id) else {
            throw ParseFailure(.malformed, "id must be a lowercase hyphenated UUID")
        }
        let name = try displayText(root["name"], context: "name", maximumBytes: maximumNameBytes)
        let group = try optional(root["group"]) { value throws(ParseFailure) in
            try displayText(value, context: "group", maximumBytes: maximumNameBytes)
        }
        let destination = try Self.destination(root["destination"])
        let naming = try Self.naming(root["naming"])
        let settings = try Self.settings(root["settings"])
        return ParsedExportPreset(schema: Int(schema), id: id, name: name, group: group, destination: destination, naming: naming,
                                  settings: settings)
    }

    // MARK: Parts

    static func destination(_ value: StrictJSONValue?) throws(ParseFailure) -> ParsedPresetDestination {
        guard case .object(let object) = value else { throw ParseFailure(.malformed, "destination must be an object") }
        try RecipeDecoder.requireKeys(object, destinationKeys, context: "destination")
        let mode = try token(object["mode"], context: "destination.mode")
        guard destinationModes.contains(mode) else { throw ParseFailure(.unsupported, "destination mode is not supported") }
        var bookmark: [UInt8]?
        var folderName: String?
        if case .object(let folder) = object["folder"] {
            guard mode == "specific" else { throw ParseFailure(.malformed, "only a specific-folder destination names a folder") }
            try RecipeDecoder.requireKeys(folder, folderKeys, context: "destination.folder")
            guard case .string(let encoded) = folder["bookmark"] else {
                throw ParseFailure(.malformed, "destination.folder.bookmark must be a base64 string")
            }
            bookmark = try base64(encoded, maximumBytes: maximumBookmarkBytes, context: "destination.folder.bookmark")
            folderName = try displayText(folder["name"], context: "destination.folder.name", maximumBytes: maximumComponentBytes)
        } else if object["folder"] != .null {
            throw ParseFailure(.malformed, "destination.folder must be null or an object")
        }
        let subfolder = try optional(object["subfolder"]) { value throws(ParseFailure) in
            try displayText(value, context: "destination.subfolder", maximumBytes: maximumComponentBytes)
        }
        return ParsedPresetDestination(mode: mode, folderBookmark: bookmark, folderName: folderName, subfolder: subfolder)
    }

    static func naming(_ value: StrictJSONValue?) throws(ParseFailure) -> ParsedPresetNaming {
        guard case .object(let object) = value else { throw ParseFailure(.malformed, "naming must be an object") }
        try RecipeDecoder.requireKeys(object, namingKeys, context: "naming")
        let version = try integer(object["templateVersion"], context: "naming.templateVersion")
        guard version >= 1 else { throw ParseFailure(.malformed, "naming.templateVersion must be at least 1") }
        guard case .string(let text) = object["template"] else { throw ParseFailure(.malformed, "naming.template must be a string") }
        let template = try FilenameTemplateParser.parse(text, version: Int(version))
        let custom = try optional(object["custom"]) { value throws(ParseFailure) in
            try displayText(value, context: "naming.custom", maximumBytes: maximumComponentBytes)
        }
        let start = try integer(object["start"], context: "naming.start")
        guard (0...maximumStart).contains(start) else { throw ParseFailure(.malformed, "naming.start must be 0...\(maximumStart)") }
        return ParsedPresetNaming(template: template, templateText: text, custom: custom, start: Int(start))
    }

    public static func settings(_ value: StrictJSONValue?) throws(ParseFailure) -> ParsedExportSettings {
        guard case .object(let object) = value else { throw ParseFailure(.malformed, "settings must be an object") }
        guard object.keys.contains("schema") else { throw ParseFailure(.malformed, "settings have no schema") }
        let schema = try integer(object["schema"], context: "settings.schema")
        guard schema >= 1 else { throw ParseFailure(.malformed, "settings.schema must be at least 1") }
        guard schema == supportedSettingsSchema else {
            throw ParseFailure(.unsupported, "export settings schema \(schema) is not supported (this build reads 2)")
        }
        try RecipeDecoder.requireKeys(object, settingsKeys, context: "settings")
        let format = try token(object["format"], context: "settings.format")
        let bitDepth = try integer(object["bitDepth"], context: "settings.bitDepth")
        guard (1...64).contains(bitDepth) else { throw ParseFailure(.malformed, "settings.bitDepth is out of range") }
        let colorSpace = try token(object["colorSpace"], context: "settings.colorSpace")
        let quality = try optional(object["quality"]) { value throws(ParseFailure) in try integer(value, context: "settings.quality") }
        if let quality, !(0...100).contains(quality) { throw ParseFailure(.malformed, "settings.quality must be 0...100") }
        guard case .bool(let lossless) = object["lossless"] else { throw ParseFailure(.malformed, "settings.lossless must be a boolean") }
        let effort = try optional(object["effort"]) { value throws(ParseFailure) in try integer(value, context: "settings.effort") }
        if let effort, !(0...100).contains(effort) { throw ParseFailure(.malformed, "settings.effort is out of range") }
        let compression = try optional(object["tiffCompression"]) { value throws(ParseFailure) in
            try token(value, context: "settings.tiffCompression")
        }

        guard case .object(let resizeObject) = object["resize"] else { throw ParseFailure(.malformed, "settings.resize must be an object") }
        try RecipeDecoder.requireKeys(resizeObject, resizeKeys, context: "settings.resize")
        let a = try optional(resizeObject["a"]) { value throws(ParseFailure) in try numberText(value, context: "settings.resize.a") }
        let b = try optional(resizeObject["b"]) { value throws(ParseFailure) in try numberText(value, context: "settings.resize.b") }
        guard case .bool(let dontEnlarge) = resizeObject["dontEnlarge"] else {
            throw ParseFailure(.malformed, "settings.resize.dontEnlarge must be a boolean")
        }
        let ppi = try integer(resizeObject["ppi"], context: "settings.resize.ppi")
        guard (1...100_000).contains(ppi) else { throw ParseFailure(.malformed, "settings.resize.ppi is out of range") }
        let resize = ParsedExportSettings.Resize(
            mode: try token(resizeObject["mode"], context: "settings.resize.mode"), a: a, b: b,
            unit: try token(resizeObject["unit"], context: "settings.resize.unit"), dontEnlarge: dontEnlarge, ppi: ppi
        )

        guard case .object(let sharpeningObject) = object["sharpening"] else {
            throw ParseFailure(.malformed, "settings.sharpening must be an object")
        }
        try RecipeDecoder.requireKeys(sharpeningObject, sharpeningKeys, context: "settings.sharpening")
        let medium = try token(sharpeningObject["medium"], context: "settings.sharpening.medium")
        let amount = try token(sharpeningObject["amount"], context: "settings.sharpening.amount")

        guard case .object(let metadataObject) = object["metadata"] else { throw ParseFailure(.malformed, "settings.metadata must be an object") }
        var removePersonInfo = true
        var expectedMetadataKeys = metadataKeys
        if let stored = metadataObject[removePersonInfoKey] {
            guard case .bool(false) = stored else {
                throw ParseFailure(.malformed, "settings.metadata.removePersonInfo is stored only as false")
            }
            removePersonInfo = false
            expectedMetadataKeys.insert(removePersonInfoKey)
        }
        try RecipeDecoder.requireKeys(metadataObject, expectedMetadataKeys, context: "settings.metadata")
        guard case .bool(let keywords) = metadataObject["keywords"], case .bool(let ratingLabel) = metadataObject["ratingLabel"],
              case .bool(let excludeLocation) = metadataObject["excludeLocation"]
        else { throw ParseFailure(.malformed, "settings.metadata flags must be booleans") }
        let metadata = ParsedExportSettings.Metadata(
            policy: try token(metadataObject["policy"], context: "settings.metadata.policy"), keywords: keywords, ratingLabel: ratingLabel,
            excludeLocation: excludeLocation, removePersonInfo: removePersonInfo
        )

        var watermark: ParsedExportSettings.Watermark?
        if case .object(let watermarkObject) = object["watermark"] {
            try RecipeDecoder.requireKeys(watermarkObject, watermarkKeys, context: "settings.watermark")
            let asset = try optional(watermarkObject["assetSHA256"]) { value throws(ParseFailure) in
                try hex64(value, context: "settings.watermark.assetSHA256")
            }
            watermark = ParsedExportSettings.Watermark(
                id: try token(watermarkObject["id"], context: "settings.watermark.id"),
                specHash: try hex64(watermarkObject["specHash"], context: "settings.watermark.specHash"),
                spec: try WatermarkFileDecoder.spec(watermarkObject["spec"]), assetSHA256: asset
            )
        } else if object["watermark"] != .null {
            throw ParseFailure(.malformed, "settings.watermark must be null or an object")
        }
        return ParsedExportSettings(
            schema: Int(schema), format: format, bitDepth: bitDepth, colorSpace: colorSpace, quality: quality, lossless: lossless,
            effort: effort, tiffCompression: compression, resize: resize, sharpening: ParsedExportSettings.Sharpening(medium: medium, amount: amount), metadata: metadata,
            watermark: watermark
        )
    }

    // MARK: Values

    static func optional<T>(_ value: StrictJSONValue?, _ body: (StrictJSONValue) throws(ParseFailure) -> T) throws(ParseFailure) -> T? {
        guard let value else { throw ParseFailure(.malformed, "a required key is missing") }
        if value == .null { return nil }
        return try body(value)
    }

    static func integer(_ value: StrictJSONValue?, context: String) throws(ParseFailure) -> Int64 {
        guard case .number(let number) = value, let integer = number.int64 else {
            throw ParseFailure(.malformed, "\(context) must be an integer")
        }
        return integer
    }

    /// A finite decimal's exact text (no exponent): what `Decimal(string:)` reads back exactly.
    static func numberText(_ value: StrictJSONValue, context: String) throws(ParseFailure) -> String {
        guard case .number(let number) = value else { throw ParseFailure(.malformed, "\(context) must be a number") }
        guard !number.text.utf8.contains(where: { $0 == UInt8(ascii: "e") || $0 == UInt8(ascii: "E") }), number.value.isFinite,
              number.value >= 0, number.value <= 1_000_000
        else { throw ParseFailure(.malformed, "\(context) must be a plain non-negative decimal up to 1000000") }
        return number.text
    }

    /// An ASCII identifier-like string (enum names, IDs): 1…64 printable ASCII, no spaces.
    static func token(_ value: StrictJSONValue?, context: String) throws(ParseFailure) -> String {
        guard case .string(let text) = value, RecipeDecoder.isToken(text) else {
            throw ParseFailure(.malformed, "\(context) must be a printable ASCII token")
        }
        return text
    }

    /// A user-visible string: 1…`maximumBytes` UTF-8 bytes, no control characters, not only
    /// white space.
    static func displayText(_ value: StrictJSONValue?, context: String, maximumBytes: Int) throws(ParseFailure) -> String {
        guard case .string(let text) = value else { throw ParseFailure(.malformed, "\(context) must be a string") }
        let count = text.utf8.count
        guard count >= 1, count <= maximumBytes else {
            throw ParseFailure(.limitExceeded, "\(context) must be 1...\(maximumBytes) bytes")
        }
        guard !text.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F || (0x80...0x9F).contains($0.value) }) else {
            throw ParseFailure(.malformed, "\(context) contains a control character")
        }
        guard text.unicodeScalars.contains(where: { $0 != " " && $0 != "\u{A0}" && $0 != "\u{3000}" }) else {
            throw ParseFailure(.malformed, "\(context) is blank")
        }
        return text
    }

    static func hex64(_ value: StrictJSONValue?, context: String) throws(ParseFailure) -> String {
        guard case .string(let text) = value, text.utf8.count == 64,
              text.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) })
        else { throw ParseFailure(.malformed, "\(context) must be 64 lowercase hex digits") }
        return text
    }

    /// Canonical padded base64 (RFC 4648 section 4) of at most `maximumBytes` bytes.
    static func base64(_ text: String, maximumBytes: Int, context: String) throws(ParseFailure) -> [UInt8] {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty, bytes.count % 4 == 0 else { throw ParseFailure(.malformed, "\(context) is not canonical base64") }
        guard bytes.count <= (maximumBytes + 2) / 3 * 4 else {
            throw ParseFailure(.limitExceeded, "\(context) must be 1...\(maximumBytes) bytes of padded base64")
        }
        let alphabet: (UInt8) -> Bool = {
            ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2B || $0 == 0x2F
        }
        let padding = bytes.reversed().prefix(while: { $0 == 0x3D }).count
        guard padding <= 2, bytes.dropLast(padding).allSatisfy(alphabet) else {
            throw ParseFailure(.malformed, "\(context) is not canonical base64")
        }
        guard let data = Data(base64Encoded: text), !data.isEmpty, data.count <= maximumBytes,
              data.base64EncodedString() == text
        else { throw ParseFailure(.malformed, "\(context) is not canonical base64") }
        return [UInt8](data)
    }
}
