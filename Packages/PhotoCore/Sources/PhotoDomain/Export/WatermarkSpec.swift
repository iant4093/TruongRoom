import Foundation

// S21c: the export watermark (OP-WATERMARK-1, document 29; S21 brief section 4; ADR-052 item 4).
//
// A watermark lives only in export settings, presets and watermark files, never in a recipe
// (docs/29:246). Its spec is frozen into the job's settings with the hash of the image it uses,
// so editing or deleting a watermark later never changes a queued or finished job.

/// What a watermark draws.
public enum WatermarkKind: String, Sendable, Hashable, Codable, CaseIterable {
    case text
    case image

    public var title: String {
        switch self {
        case .text: "Text"
        case .image: "Image"
        }
    }
}

/// The nine-point anchor (rows top, middle, bottom × columns left, centre, right).
public enum WatermarkAnchor: String, Sendable, Hashable, Codable, CaseIterable {
    case topLeft, top, topRight, left, center, right, bottomLeft, bottom, bottomRight

    public enum Horizontal: Sendable { case leading, center, trailing }
    public enum Vertical: Sendable { case top, middle, bottom }

    public var horizontal: Horizontal {
        switch self {
        case .topLeft, .left, .bottomLeft: .leading
        case .top, .center, .bottom: .center
        case .topRight, .right, .bottomRight: .trailing
        }
    }

    public var vertical: Vertical {
        switch self {
        case .topLeft, .top, .topRight: .top
        case .left, .center, .right: .middle
        case .bottomLeft, .bottom, .bottomRight: .bottom
        }
    }

    public var title: String {
        switch self {
        case .topLeft: "Top left"
        case .top: "Top"
        case .topRight: "Top right"
        case .left: "Left"
        case .center: "Centre"
        case .right: "Right"
        case .bottomLeft: "Bottom left"
        case .bottom: "Bottom"
        case .bottomRight: "Bottom right"
        }
    }
}

/// Font weights offered for text marks (system fonts only; nothing is bundled).
public enum WatermarkFontWeight: String, Sendable, Hashable, Codable, CaseIterable {
    case regular, medium, semibold, bold

    public var title: String {
        switch self {
        case .regular: "Regular"
        case .medium: "Medium"
        case .semibold: "Semibold"
        case .bold: "Bold"
        }
    }

    /// CoreText's normalized weight trait (−1…1) for the face search.
    public var weightTrait: Double {
        switch self {
        case .regular: 0.0
        case .medium: 0.23
        case .semibold: 0.3
        case .bold: 0.4
        }
    }
}

/// An 8-bit sRGB color, stored as `#RRGGBB`.
public struct WatermarkColor: Sendable, Hashable, Codable, CustomStringConvertible {
    public let red: Int
    public let green: Int
    public let blue: Int

    public init(red: Int, green: Int, blue: Int) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    public static let white = WatermarkColor(red: 255, green: 255, blue: 255)
    public static let black = WatermarkColor(red: 0, green: 0, blue: 0)

    public var isValid: Bool { (0...255).contains(red) && (0...255).contains(green) && (0...255).contains(blue) }

    /// `#RRGGBB`, uppercase.
    public var description: String {
        guard isValid else { return "#invalid" }
        return "#" + [red, green, blue].map { String(format: "%02X", $0) }.joined()
    }

    /// Parses exactly `#RRGGBB` (either case).
    public init?(hex: String) {
        let scalars = Array(hex.unicodeScalars)
        guard scalars.count == 7, scalars[0] == "#" else { return nil }
        // Hex digits only: `Int(_:radix:)` alone would also take a sign ("#+F-0+0").
        guard scalars.dropFirst().allSatisfy({ $0.properties.isASCIIHexDigit }) else { return nil }
        var values: [Int] = []
        for index in stride(from: 1, to: 7, by: 2) {
            guard let value = Int(String(String.UnicodeScalarView(scalars[index...(index + 1)])), radix: 16) else { return nil }
            values.append(value)
        }
        self.init(red: values[0], green: values[1], blue: values[2])
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let color = WatermarkColor(hex: text) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "watermark color must be #RRGGBB")
        }
        self = color
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

/// The image a mark draws: a file in the app's export asset store, by content hash. The pixel size
/// is recorded so geometry, preflight and memory estimates never need the file.
public struct WatermarkImageReference: Sendable, Hashable, Codable {
    public enum Format: String, Sendable, Hashable, Codable, CaseIterable {
        case png, jpeg
    }

    /// Lowercase hex SHA-256 of the file's bytes.
    public let sha256: String
    public let width: Int
    public let height: Int
    public let format: Format

    public init(sha256: String, width: Int, height: Int, format: Format) {
        self.sha256 = sha256
        self.width = width
        self.height = height
        self.format = format
    }
}

/// Limits of OP-WATERMARK-1 v1 (S21 brief section 4).
public enum WatermarkLimits {
    public static let schema = 1
    /// Text marks: at most this many characters, one line.
    public static let maximumTextCharacters = 256
    public static let maximumFontFamilyCharacters = 128
    /// Size in permille of the output's short edge (0.5 %…25 %).
    public static let sizePermilleRange = 5...250
    /// Insets in permille of the output's short edge (0…25 %).
    public static let insetPermilleRange = 0...250
    /// Opacity in percent. 0 would draw nothing, so it is not offered.
    public static let opacityRange = 1...100
    public static let rotations = [0, 90, 180, 270]
    /// Watermark image files: checked from the file size and the header **before** any decode.
    public static let maximumAssetBytes = 20 * 1024 * 1024
    /// The decompression-bomb ceiling of the header check (S21 brief section 4).
    public static let maximumAssetHeaderPixels = 64_000_000
    /// The working limit of this build: the image is decoded to linear float (16 B per pixel) inside
    /// the export lease, so it is bounded more tightly than the header ceiling (256 MiB at most).
    public static let maximumAssetPixels = 16_777_216
    public static let maximumAssetSide = 8192
    /// Below this em size in output pixels the preflight warns that the text is very small.
    public static let smallTextPixels = 8.0
    /// The shadow: offset 0.08 em down and right, Gaussian σ 0.06 em, black at 50 %.
    public static let shadowOffsetEm = 0.08
    public static let shadowSigmaEm = 0.06
    public static let shadowOpacity = 0.5
    /// The text layer's margin without a shadow (room for glyphs that overhang their advance).
    public static let textMarginEm = 0.1
    /// Watermark files and the spec in settings are small.
    public static let maximumFileBytes = 256 * 1024
    public static let maximumNameCharacters = 128
}

/// The tokens a text mark may contain (`{year}`, `{copyright}`).
public enum WatermarkToken: String, Sendable, Hashable, CaseIterable {
    case year
    case copyright

    public var placeholder: String { "{\(rawValue)}" }
}

/// The values the tokens take for one photo. `{copyright}` is the effective copyright (S21e,
/// C19-16): the catalog's value at the exported revision, else the original file's copyright
/// notice. `{year}` is the year of the original's capture date. A missing value is empty.
public struct WatermarkTokenValues: Sendable, Hashable {
    public let year: String?
    public let copyright: String?

    public init(year: String?, copyright: String?) {
        self.year = year
        self.copyright = copyright
    }

    public static let empty = WatermarkTokenValues(year: nil, copyright: nil)

    /// The year of an Exif date (`YYYY:MM:DD HH:MM:SS`) or an ISO date (`YYYY-…`), or nil.
    public static func year(fromCaptureDate text: String?) -> String? {
        guard let text, text.count >= 4 else { return nil }
        let prefix = String(text.prefix(4))
        guard prefix.allSatisfy({ $0.isASCII && $0.isNumber }), prefix != "0000" else { return nil }
        if text.count > 4 {
            let separator = text[text.index(text.startIndex, offsetBy: 4)]
            guard separator == ":" || separator == "-" else { return nil }
        }
        return prefix
    }
}

/// OP-WATERMARK-1 spec **v1** (S21 brief section 4; ADR-052 item 4 defaults). Lengths are integer
/// permille of the output's **short edge**, so a mark keeps its relative size at any output size
/// and orientation. Canonical JSON (sorted keys, explicit nulls) is what `specHash` covers.
///
///     {"anchor":"bottomRight","color":"#FFFFFF","fontFamily":null,"fontWeight":"regular","image":null,
///      "insetXPermille":20,"insetYPermille":20,"kind":"text","opacity":60,"rotation":0,"schema":1,
///      "shadow":false,"sizePermille":30,"text":"© {year} {copyright}"}
///
/// Text marks use `text`, `fontFamily` (nil: the system UI font), `fontWeight`, `color` and
/// `shadow`; their size is the em size. Image marks use `image`; their size is the image's long edge.
public struct WatermarkSpec: Sendable, Hashable {
    public let kind: WatermarkKind
    public let text: String?
    public let fontFamily: String?
    public let fontWeight: WatermarkFontWeight
    public let color: WatermarkColor
    public let shadow: Bool
    public let image: WatermarkImageReference?
    public let sizePermille: Int
    public let opacity: Int
    public let anchor: WatermarkAnchor
    public let insetXPermille: Int
    public let insetYPermille: Int
    public let rotation: Int

    public init(
        kind: WatermarkKind, text: String? = nil, fontFamily: String? = nil, fontWeight: WatermarkFontWeight = .regular,
        color: WatermarkColor = .white, shadow: Bool = false, image: WatermarkImageReference? = nil, sizePermille: Int,
        opacity: Int, anchor: WatermarkAnchor, insetXPermille: Int, insetYPermille: Int, rotation: Int = 0
    ) {
        self.kind = kind
        self.text = text
        self.fontFamily = fontFamily
        self.fontWeight = fontWeight
        self.color = color
        self.shadow = shadow
        self.image = image
        self.sizePermille = sizePermille
        self.opacity = opacity
        self.anchor = anchor
        self.insetXPermille = insetXPermille
        self.insetYPermille = insetYPermille
        self.rotation = rotation
    }

    /// ADR-052 item 4: "© {year} {copyright}", the system font, 3 % of the short edge, white at
    /// 60 % opacity, bottom right with a 2 % inset, no shadow.
    public static let defaultText = "© {year} {copyright}"
    public static let defaultTextSpec = WatermarkSpec(
        kind: .text, text: defaultText, sizePermille: 30, opacity: 60, anchor: .bottomRight, insetXPermille: 20, insetYPermille: 20
    )

    /// ADR-052 item 4: a logo is sized at 15 % of the short edge (its long edge), with the text
    /// mark's other defaults.
    public static func defaultImageSpec(_ image: WatermarkImageReference) -> WatermarkSpec {
        WatermarkSpec(kind: .image, image: image, sizePermille: 150, opacity: 60, anchor: .bottomRight, insetXPermille: 20, insetYPermille: 20)
    }

    // MARK: Editing

    /// The same spec with the fields its kind does not use reset, so equal choices hash equally:
    /// an image mark has no text, font, color or shadow; a text mark has no image.
    public func normalized() -> WatermarkSpec {
        switch kind {
        case .text:
            WatermarkSpec(kind: .text, text: text, fontFamily: fontFamily, fontWeight: fontWeight, color: color, shadow: shadow, image: nil,
                          sizePermille: sizePermille, opacity: opacity, anchor: anchor, insetXPermille: insetXPermille,
                          insetYPermille: insetYPermille, rotation: rotation)
        case .image:
            WatermarkSpec(kind: .image, text: nil, fontFamily: nil, fontWeight: .regular, color: .white, shadow: false, image: image,
                          sizePermille: sizePermille, opacity: opacity, anchor: anchor, insetXPermille: insetXPermille,
                          insetYPermille: insetYPermille, rotation: rotation)
        }
    }

    /// A copy with some fields changed (the editor sheet).
    public func with(
        kind: WatermarkKind? = nil, text: String?? = nil, fontFamily: String?? = nil, fontWeight: WatermarkFontWeight? = nil,
        color: WatermarkColor? = nil, shadow: Bool? = nil, image: WatermarkImageReference?? = nil, sizePermille: Int? = nil,
        opacity: Int? = nil, anchor: WatermarkAnchor? = nil, insetXPermille: Int? = nil, insetYPermille: Int? = nil, rotation: Int? = nil
    ) -> WatermarkSpec {
        WatermarkSpec(
            kind: kind ?? self.kind, text: text ?? self.text, fontFamily: fontFamily ?? self.fontFamily, fontWeight: fontWeight ?? self.fontWeight,
            color: color ?? self.color, shadow: shadow ?? self.shadow, image: image ?? self.image, sizePermille: sizePermille ?? self.sizePermille,
            opacity: opacity ?? self.opacity, anchor: anchor ?? self.anchor, insetXPermille: insetXPermille ?? self.insetXPermille,
            insetYPermille: insetYPermille ?? self.insetYPermille, rotation: rotation ?? self.rotation
        )
    }

    // MARK: Validation

    /// The first problem as (field, reason), or nil. Every field of spec v1 is implemented in this
    /// build, so a problem is always an invalid value (`invalidInput`), never a later feature.
    public func validationProblem() -> (field: String, reason: String)? {
        switch kind {
        case .text:
            guard let text else { return ("text", "a text watermark needs text") }
            if let problem = Self.textProblem(text) { return ("text", problem) }
            if let family = fontFamily {
                if family.isEmpty || family.count > WatermarkLimits.maximumFontFamilyCharacters {
                    return ("fontFamily", "must be 1…\(WatermarkLimits.maximumFontFamilyCharacters) characters")
                }
                if family.hasPrefix(".") || family.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
                    return ("fontFamily", "is not an installed font family name")
                }
            }
            guard color.isValid else { return ("color", "must be #RRGGBB") }
            if image != nil { return ("image", "a text watermark has no image") }
        case .image:
            guard let image else { return ("image", "an image watermark needs an image") }
            if let problem = Self.imageProblem(image) { return ("image.\(problem.field)", problem.reason) }
            if text != nil || fontFamily != nil || shadow || fontWeight != .regular || color != .white {
                return ("text", "an image watermark has no text, font, color or shadow")
            }
        }
        guard WatermarkLimits.sizePermilleRange.contains(sizePermille) else { return ("sizePermille", "must be 5…250 (0.5 %…25 %)") }
        guard WatermarkLimits.opacityRange.contains(opacity) else { return ("opacity", "must be 1…100") }
        guard WatermarkLimits.insetPermilleRange.contains(insetXPermille) else { return ("insetXPermille", "must be 0…250 (0 %…25 %)") }
        guard WatermarkLimits.insetPermilleRange.contains(insetYPermille) else { return ("insetYPermille", "must be 0…250 (0 %…25 %)") }
        guard WatermarkLimits.rotations.contains(rotation) else { return ("rotation", "must be 0, 90, 180 or 270") }
        return nil
    }

    /// Why `text` cannot be a watermark text, or nil: one line of at most 256 characters with no
    /// control characters, and every `{` starts `{year}` or `{copyright}`.
    public static func textProblem(_ text: String) -> String? {
        if text.trimmingCharacters(in: .whitespaces).isEmpty { return "is empty" }
        if text.count > WatermarkLimits.maximumTextCharacters { return "is longer than \(WatermarkLimits.maximumTextCharacters) characters" }
        if text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || $0 == "\u{2028}" || $0 == "\u{2029}" }) {
            return "must be one line without control characters"
        }
        var stripped = text
        for token in WatermarkToken.allCases { stripped = stripped.replacingOccurrences(of: token.placeholder, with: "") }
        if stripped.contains("{") || stripped.contains("}") { return "has a brace that is not part of {year} or {copyright}" }
        return nil
    }

    static func imageProblem(_ image: WatermarkImageReference) -> (field: String, reason: String)? {
        guard image.sha256.utf8.count == 64, image.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            return ("sha256", "must be 64 lowercase hex digits")
        }
        guard image.width >= 1, image.height >= 1, image.width <= WatermarkLimits.maximumAssetSide,
              image.height <= WatermarkLimits.maximumAssetSide, image.width * image.height <= WatermarkLimits.maximumAssetPixels
        else { return ("size", "must be 1…8192 px per side and at most 16 MP") }
        return nil
    }

    public func validate() throws(PhotoError) {
        if let problem = validationProblem() {
            throw PhotoError(.invalidInput, safeDiagnostic: "watermark field \(problem.field): \(problem.reason)")
        }
    }

    // MARK: Tokens

    /// The tokens this spec's text uses.
    public var tokens: Set<WatermarkToken> {
        guard kind == .text, let text else { return [] }
        return Set(WatermarkToken.allCases.filter { text.contains($0.placeholder) })
    }

    /// The text drawn for one photo: each token replaced by its value (empty when missing), runs of
    /// white space made one space, and the ends trimmed. Empty means nothing is drawn.
    public func resolvedText(_ values: WatermarkTokenValues) -> String {
        guard kind == .text, let text else { return "" }
        let replaced = text
            .replacingOccurrences(of: WatermarkToken.year.placeholder, with: values.year ?? "")
            .replacingOccurrences(of: WatermarkToken.copyright.placeholder, with: values.copyright ?? "")
        return replaced.split(whereSeparator: { $0 == " " || $0 == "\t" || $0.isNewline }).joined(separator: " ")
    }

    // MARK: Canonical bytes

    /// Sorted-key JSON with explicit nulls: the bytes `specHash` is the SHA-256 of.
    public func canonicalBytes() throws(PhotoError) -> Data {
        try CanonicalJSON.encode(self)
    }

    /// "Text: © {year} {copyright}, 3 %, bottom right" / "Image 400 × 120, 15 %, bottom right".
    public var summary: String {
        let size = Self.percentText(sizePermille)
        switch kind {
        case .text: return "Text “\(text ?? "")”, \(size), \(anchor.title.lowercased())"
        case .image: return "Image \(image.map { "\($0.width) × \($0.height)" } ?? "?"), \(size), \(anchor.title.lowercased())"
        }
    }

    /// "3 %", "2.5 %", "0.5 %".
    public static func percentText(_ permille: Int) -> String {
        permille % 10 == 0 ? "\(permille / 10) %" : "\(permille / 10).\(permille % 10) %"
    }
}

extension WatermarkSpec: Codable {
    enum CodingKeys: String, CodingKey {
        case anchor, color, fontFamily, fontWeight, image, insetXPermille, insetYPermille, kind, opacity, rotation, schema, shadow,
             sizePermille, text
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let schema = try container.decode(Int.self, forKey: .schema)
        guard schema == WatermarkLimits.schema else {
            throw DecodingError.dataCorruptedError(forKey: .schema, in: container, debugDescription: "unsupported watermark schema")
        }
        self.init(
            kind: try container.decode(WatermarkKind.self, forKey: .kind), text: try container.decodeIfPresent(String.self, forKey: .text),
            fontFamily: try container.decodeIfPresent(String.self, forKey: .fontFamily),
            fontWeight: try container.decode(WatermarkFontWeight.self, forKey: .fontWeight),
            color: try container.decode(WatermarkColor.self, forKey: .color), shadow: try container.decode(Bool.self, forKey: .shadow),
            image: try container.decodeIfPresent(WatermarkImageReference.self, forKey: .image),
            sizePermille: try container.decode(Int.self, forKey: .sizePermille), opacity: try container.decode(Int.self, forKey: .opacity),
            anchor: try container.decode(WatermarkAnchor.self, forKey: .anchor),
            insetXPermille: try container.decode(Int.self, forKey: .insetXPermille),
            insetYPermille: try container.decode(Int.self, forKey: .insetYPermille), rotation: try container.decode(Int.self, forKey: .rotation)
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(anchor, forKey: .anchor)
        try container.encode(color, forKey: .color)
        if let fontFamily { try container.encode(fontFamily, forKey: .fontFamily) } else { try container.encodeNil(forKey: .fontFamily) }
        try container.encode(fontWeight, forKey: .fontWeight)
        if let image { try container.encode(image, forKey: .image) } else { try container.encodeNil(forKey: .image) }
        try container.encode(insetXPermille, forKey: .insetXPermille)
        try container.encode(insetYPermille, forKey: .insetYPermille)
        try container.encode(kind, forKey: .kind)
        try container.encode(opacity, forKey: .opacity)
        try container.encode(rotation, forKey: .rotation)
        try container.encode(WatermarkLimits.schema, forKey: .schema)
        try container.encode(shadow, forKey: .shadow)
        try container.encode(sizePermille, forKey: .sizePermille)
        if let text { try container.encode(text, forKey: .text) } else { try container.encodeNil(forKey: .text) }
    }
}

/// The `watermark` object of export settings schema 2 (S21 brief 5.2): the chosen watermark's id,
/// a frozen copy of its spec, the spec's hash and, for an image mark, the asset's hash. The job's
/// frozen settings therefore fully describe the mark; the asset bytes are read from the store by
/// hash at render time and verified again.
public struct ExportWatermarkReference: Sendable, Hashable {
    /// The watermark file's id (a lowercase UUID).
    public let id: String
    /// Lowercase hex SHA-256 of `spec.canonicalBytes()`.
    public let specHash: String
    public let spec: WatermarkSpec
    /// `spec.image?.sha256` (nil for text marks), kept at the top level as the brief's schema has it.
    public let assetSHA256: String?

    public init(id: String, specHash: String, spec: WatermarkSpec) {
        self.id = id
        self.specHash = specHash
        self.spec = spec
        assetSHA256 = spec.image?.sha256
    }

    /// Exactly these values (decoders and tests; ``validationProblem()`` judges them).
    public init(id: String, specHash: String, spec: WatermarkSpec, assetSHA256: String?) {
        self.id = id
        self.specHash = specHash
        self.spec = spec
        self.assetSHA256 = assetSHA256
    }

    /// The first problem as (field, reason), or nil. Whether `specHash` is the spec's SHA-256 needs a
    /// digester: ``verifySpecHash(_:)`` checks it (the coordinator does, before rendering).
    public func validationProblem() -> (field: String, reason: String)? {
        guard UUID(uuidString: id) != nil, id == id.lowercased() else { return ("id", "must be a lowercase UUID") }
        guard specHash.utf8.count == 64, specHash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            return ("specHash", "must be 64 lowercase hex digits")
        }
        if let problem = spec.validationProblem() { return ("spec.\(problem.field)", problem.reason) }
        guard assetSHA256 == spec.image?.sha256 else { return ("assetSHA256", "must be the spec's image hash") }
        return nil
    }

    /// True when `specHash` is the SHA-256 (lowercase hex) of the spec's canonical bytes.
    public func verifySpecHash(_ sha256Hex: (Data) -> String) -> Bool {
        guard let bytes = try? spec.canonicalBytes() else { return false }
        return sha256Hex(bytes) == specHash
    }
}

extension ExportWatermarkReference: Codable {
    enum CodingKeys: String, CodingKey { case assetSHA256, id, spec, specHash }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try container.decode(String.self, forKey: .id), specHash: try container.decode(String.self, forKey: .specHash),
                  spec: try container.decode(WatermarkSpec.self, forKey: .spec),
                  assetSHA256: try container.decodeIfPresent(String.self, forKey: .assetSHA256))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let assetSHA256 { try container.encode(assetSHA256, forKey: .assetSHA256) } else { try container.encodeNil(forKey: .assetSHA256) }
        try container.encode(id, forKey: .id)
        try container.encode(spec, forKey: .spec)
        try container.encode(specHash, forKey: .specHash)
    }
}

/// A watermark file (`Watermarks/<id>.trwatermark.json`, schema 1): a name and a spec. Files are
/// global, shared by every catalog, as Lightroom's watermarks are (ADR-052 item 3 for presets).
public struct WatermarkRecord: Sendable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let spec: WatermarkSpec

    public init(id: String, name: String, spec: WatermarkSpec) {
        self.id = id
        self.name = name
        self.spec = spec
    }

    /// A new record with a fresh lowercase UUID.
    public static func new(name: String, spec: WatermarkSpec) -> WatermarkRecord {
        WatermarkRecord(id: UUID().uuidString.lowercased(), name: name, spec: spec)
    }

    /// Why `name` cannot name a watermark, or nil: 1…128 characters after trimming, one line.
    public static func nameProblem(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "The name is empty" }
        if trimmed.count > WatermarkLimits.maximumNameCharacters { return "The name is longer than \(WatermarkLimits.maximumNameCharacters) characters" }
        if trimmed.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) { return "The name must be one line" }
        return nil
    }

    /// The key two names collide on: NFC, case-folded, trimmed.
    public static func nameKey(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespaces).precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: nil)
    }

    public func validationProblem() -> String? {
        guard UUID(uuidString: id) != nil, id == id.lowercased() else { return "the id is not a lowercase UUID" }
        if let problem = Self.nameProblem(name) { return problem }
        if let problem = spec.validationProblem() { return "watermark field \(problem.field): \(problem.reason)" }
        return nil
    }
}

/// Everything the renderer needs for one photo's mark: the frozen spec, the text with its tokens
/// resolved, and the image bytes read from the store (already verified against `spec.image.sha256`).
public struct WatermarkRenderInput: Sendable, Hashable {
    public let spec: WatermarkSpec
    public let specHash: String
    /// The text to draw (text marks); empty draws nothing.
    public let text: String?
    /// The image file's bytes (image marks).
    public let imageBytes: Data?

    public init(spec: WatermarkSpec, specHash: String, text: String?, imageBytes: Data?) {
        self.spec = spec
        self.specHash = specHash
        self.text = text
        self.imageBytes = imageBytes
    }
}

/// Fixed diagnostics of the watermark path (compared by the coordinator to pick the remedy text).
public enum WatermarkErrors {
    /// The image a frozen watermark needs is not in the export asset store (S21 brief 5.6).
    public static let imageMissing = "watermark image missing"
}
