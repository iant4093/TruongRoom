/// The fields of a watermark spec as stored (S21c; OP-WATERMARK-1 v1). PhotoParsers has no
/// project dependency, so the values stay plain; PhotoImaging maps them to `WatermarkSpec` and its
/// validation judges the ranges and the token grammar.
public struct ParsedWatermarkSpec: Sendable, Hashable {
    public struct Image: Sendable, Hashable {
        public let sha256: String
        public let width: Int
        public let height: Int
        public let format: String
    }

    public let kind: String
    public let text: String?
    public let fontFamily: String?
    public let fontWeight: String
    public let color: String
    public let shadow: Bool
    public let image: Image?
    public let sizePermille: Int
    public let opacity: Int
    public let anchor: String
    public let insetXPermille: Int
    public let insetYPermille: Int
    public let rotation: Int
}

/// One watermark file: `{"id": <lowercase UUID>, "name": <string>, "schema": 1, "spec": {…}}`.
public struct ParsedWatermarkFile: Sendable, Hashable {
    public let id: String
    public let name: String
    public let spec: ParsedWatermarkSpec
}

/// A strict decoder of watermark files (`Watermarks/<id>.trwatermark.json`, S21 brief 5.1):
/// ≤ 256 KiB, strict JSON (no duplicate keys, no BOM, well-formed UTF-8), exactly the schema 1
/// keys with their JSON types, strings and integers bounded. A newer schema is `unsupported`, so
/// the app lists the file as "couldn't be read" and never rewrites it.
public enum WatermarkFileDecoder {
    public static let maximumBytes = 256 * 1024
    public static let supportedSchema: Int64 = 1
    public static let fileKeys: Set<String> = ["id", "name", "schema", "spec"]
    public static let specKeys: Set<String> = [
        "anchor", "color", "fontFamily", "fontWeight", "image", "insetXPermille", "insetYPermille", "kind", "opacity", "rotation", "schema",
        "shadow", "sizePermille", "text",
    ]
    public static let imageKeys: Set<String> = ["format", "height", "sha256", "width"]
    static let limits = StrictJSONLimits(maximumBytes: maximumBytes, maximumDepth: 8, maximumValues: 256, maximumNumberLength: 24)

    public static func decode(_ bytes: [UInt8]) throws(ParseFailure) -> ParsedWatermarkFile {
        let document = try StrictJSON.parse(bytes, limits: limits)
        guard case .object(let root) = document else { throw ParseFailure(.malformed, "a watermark file must be a JSON object") }
        // A newer schema is reported as such even when its keys differ.
        let schema = try integer(root["schema"], context: "schema", range: 1...1_000_000)
        guard schema == supportedSchema else {
            throw ParseFailure(.unsupported, "watermark file schema \(schema) is not supported (this build reads 1)")
        }
        try RecipeDecoder.requireKeys(root, fileKeys, context: "watermark file")
        guard case .string(let id) = root["id"], RecipeDecoder.isLowercaseUUID(id) else {
            throw ParseFailure(.malformed, "id must be a lowercase hyphenated UUID")
        }
        let name = try string(root["name"], context: "name", maximumScalars: 128)
        guard let name else { throw ParseFailure(.malformed, "name must be a string") }
        return ParsedWatermarkFile(id: id, name: name, spec: try spec(root["spec"]))
    }

    /// The spec object alone (also the shape inside export settings).
    public static func spec(_ value: StrictJSONValue?) throws(ParseFailure) -> ParsedWatermarkSpec {
        guard case .object(let object) = value else { throw ParseFailure(.malformed, "spec must be an object") }
        let schema = try integer(object["schema"], context: "spec.schema", range: 1...1_000_000)
        guard schema == supportedSchema else { throw ParseFailure(.unsupported, "watermark spec schema \(schema) is not supported") }
        try RecipeDecoder.requireKeys(object, specKeys, context: "spec")
        guard case .bool(let shadow) = object["shadow"] else { throw ParseFailure(.malformed, "spec.shadow must be a boolean") }
        var image: ParsedWatermarkSpec.Image?
        switch object["image"] {
        case .null?:
            image = nil
        case .object(let fields)?:
            try RecipeDecoder.requireKeys(fields, imageKeys, context: "spec.image")
            guard let sha = try string(fields["sha256"], context: "spec.image.sha256", maximumScalars: 64) else {
                throw ParseFailure(.malformed, "spec.image.sha256 must be a string")
            }
            guard let format = try string(fields["format"], context: "spec.image.format", maximumScalars: 8) else {
                throw ParseFailure(.malformed, "spec.image.format must be a string")
            }
            image = ParsedWatermarkSpec.Image(
                sha256: sha, width: Int(try integer(fields["width"], context: "spec.image.width", range: 1...1_000_000)),
                height: Int(try integer(fields["height"], context: "spec.image.height", range: 1...1_000_000)), format: format
            )
        default:
            throw ParseFailure(.malformed, "spec.image must be an object or null")
        }
        func required(_ key: String, _ maximum: Int) throws(ParseFailure) -> String {
            guard let text = try string(object[key], context: "spec.\(key)", maximumScalars: maximum) else {
                throw ParseFailure(.malformed, "spec.\(key) must be a string")
            }
            return text
        }
        return ParsedWatermarkSpec(
            kind: try required("kind", 16), text: try string(object["text"], context: "spec.text", maximumScalars: 1024, nullable: true),
            fontFamily: try string(object["fontFamily"], context: "spec.fontFamily", maximumScalars: 256, nullable: true),
            fontWeight: try required("fontWeight", 16), color: try required("color", 16), shadow: shadow, image: image,
            sizePermille: Int(try integer(object["sizePermille"], context: "spec.sizePermille", range: 0...100_000)),
            opacity: Int(try integer(object["opacity"], context: "spec.opacity", range: 0...100_000)), anchor: try required("anchor", 16),
            insetXPermille: Int(try integer(object["insetXPermille"], context: "spec.insetXPermille", range: 0...100_000)),
            insetYPermille: Int(try integer(object["insetYPermille"], context: "spec.insetYPermille", range: 0...100_000)),
            rotation: Int(try integer(object["rotation"], context: "spec.rotation", range: 0...100_000))
        )
    }

    static func integer(_ value: StrictJSONValue?, context: String, range: ClosedRange<Int64>) throws(ParseFailure) -> Int64 {
        guard case .number(let number) = value, let integer = number.int64 else { throw ParseFailure(.malformed, "\(context) must be an integer") }
        guard range.contains(integer) else { throw ParseFailure(.malformed, "\(context) is out of range") }
        return integer
    }

    /// A string of at most `maximumScalars` Unicode scalars; nil only for JSON null when `nullable`.
    static func string(_ value: StrictJSONValue?, context: String, maximumScalars: Int, nullable: Bool = false) throws(ParseFailure) -> String? {
        switch value {
        case .string(let text)?:
            guard text.unicodeScalars.count <= maximumScalars else { throw ParseFailure(.limitExceeded, "\(context) is too long") }
            return text
        case .null? where nullable:
            return nil
        default:
            throw ParseFailure(.malformed, "\(context) must be a string\(nullable ? " or null" : "")")
        }
    }
}
