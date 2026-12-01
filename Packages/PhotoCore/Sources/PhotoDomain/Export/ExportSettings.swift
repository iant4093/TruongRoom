import Foundation

/// Output formats of the Export workspace, in menu order (ADR-052 item 1): JPEG, TIFF, PNG, HEIC,
/// AVIF, JPEG XL. S06 delivered JPEG and 16-bit TIFF; S21a adds the rest through the same
/// `ImageEncoder` registry (ADR-038).
///
/// The raw values are the `format` names of the settings schema 2 (S21 brief 5.2). S06's v1 name
/// `"tiff16"` still reads as ``tiff`` (its settings were always 16-bit, uncompressed), so stored
/// v1 job intents and preferences keep working.
public enum ExportFormat: Sendable, Hashable, CaseIterable {
    case jpeg
    case tiff
    case png
    case heic
    case avif
    case jxl
}

extension ExportFormat: RawRepresentable, Codable {
    /// S06's v1 name of 16-bit TIFF.
    public static let legacyTIFF16Name = "tiff16"

    public init?(rawValue: String) {
        switch rawValue {
        case "jpeg": self = .jpeg
        case "tiff", Self.legacyTIFF16Name: self = .tiff
        case "png": self = .png
        case "heic": self = .heic
        case "avif": self = .avif
        case "jxl": self = .jxl
        default: return nil
        }
    }

    public var rawValue: String {
        switch self {
        case .jpeg: "jpeg"
        case .tiff: "tiff"
        case .png: "png"
        case .heic: "heic"
        case .avif: "avif"
        case .jxl: "jxl"
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let name = try container.decode(String.self)
        guard let format = ExportFormat(rawValue: name) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "unknown export format")
        }
        self = format
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

extension ExportFormat {
    /// The file extension of an output (ADR-045 item 1, ADR-052 item 4).
    public var fileExtension: String {
        switch self {
        case .jpeg: "jpg"
        case .tiff: "tif"
        case .png: "png"
        case .heic: "heic"
        case .avif: "avif"
        case .jxl: "jxl"
        }
    }

    /// The menu title.
    public var title: String {
        switch self {
        case .jpeg: "JPEG"
        case .tiff: "TIFF"
        case .png: "PNG"
        case .heic: "HEIC"
        case .avif: "AVIF"
        case .jxl: "JPEG XL"
        }
    }

    /// The uniform type identifier an independent reopen reports.
    public var typeIdentifier: String {
        switch self {
        case .jpeg: "public.jpeg"
        case .tiff: "public.tiff"
        case .png: "public.png"
        case .heic: "public.heic"
        case .avif: "public.avif"
        case .jxl: "public.jpeg-xl"
        }
    }

    /// Bit depths offered, ascending (S21 brief 2.1; no format offers 12-bit, C21-13). "10" means a
    /// 16-bit raster handed to ImageIO, which writes a 10-bit stream (read back and recorded).
    public var bitDepths: [Int] {
        switch self {
        case .jpeg: [8]
        case .tiff, .png, .jxl: [8, 16]
        case .heic, .avif: [8, 10]
        }
    }

    /// ADR-045: TIFF is 16-bit; every other format starts at 8-bit.
    public var defaultBitDepth: Int { self == .tiff ? 16 : 8 }

    /// The color spaces offered at `bitDepth` (ADR-052 item 1): sRGB, Display P3, Adobe RGB (1998)
    /// and Rec. 2020 everywhere; ProPhoto RGB only for 16-bit TIFF, PNG and JPEG XL.
    public func colorSpaces(bitDepth: Int) -> [ExportColorSpace] {
        var spaces: [ExportColorSpace] = [.srgb, .displayP3, .adobeRGB1998, .rec2020]
        if bitDepth == 16, self == .tiff || self == .png || self == .jxl { spaces.append(.prophoto) }
        return spaces
    }

    /// sRGB, except AVIF and HEIC: Display P3, which ImageIO tags with an ICC profile (ADR-038 item 1;
    /// ADR-089 item 1: on macOS 27 ImageIO writes an sRGB HEIC, like an sRGB AVIF, as "unspecified").
    public var defaultColorSpace: ExportColorSpace { self == .avif || self == .heic ? .displayP3 : .srgb }

    /// The format writes sRGB as "unspecified" colour (nclx 2/2/6, no ICC profile), which readers treat as
    /// sRGB by convention: AVIF (ADR-038 item 1) and HEIC (ADR-089 item 1).
    public var writesSRGBAsUnspecified: Bool { self == .avif || self == .heic }

    /// The format has a lossy quality (0…100).
    public var hasQuality: Bool { self == .jpeg || self == .heic || self == .avif || self == .jxl }

    /// The format is lossless by nature (no lossy mode).
    public var isAlwaysLossless: Bool { self == .tiff || self == .png }

    /// The user can choose lossless (JPEG XL only; AVIF has no lossless mode, ADR-038 item 1).
    public var offersLosslessChoice: Bool { self == .jxl }

    /// Encoder effort (JPEG XL 1…7; ADR-038 item 3 caps it at 7 at every size).
    public var effortRange: ClosedRange<Int>? { self == .jxl ? 1...ExportSettings.maximumJXLEffort : nil }

    /// The quality the encoder can actually take. ImageIO's AVIF writer fails at 1.0 and leaves a
    /// 0-byte file (Q17), so 100 is written as 99.
    public var maximumEncodedQualityPercent: Int { self == .avif ? 99 : 100 }

    /// TIFF compressions this build has qualified. LZW and Deflate stay refused until measurement
    /// M21-3 shows ImageIO honors them at both depths (C21-14).
    public var qualifiedTIFFCompressions: [ExportTIFFCompression] { self == .tiff ? [.none] : [] }

    /// Why this format cannot use `colorSpace` at `bitDepth`, or nil.
    public func refusal(colorSpace: ExportColorSpace, bitDepth: Int) -> String? {
        if colorSpaces(bitDepth: bitDepth).contains(colorSpace) { return nil }
        if colorSpace == .prophoto { return "ProPhoto RGB needs 16-bit TIFF, PNG or JPEG XL" }
        return "\(colorSpace.title) is not available for \(title)"
    }

    /// Why this format cannot use `bitDepth`, or nil.
    public func refusal(bitDepth: Int) -> String? {
        if bitDepths.contains(bitDepth) { return nil }
        switch bitDepth {
        case 10: return "10-bit is available for HEIC and AVIF"
        case 16: return self == .jpeg ? "JPEG is 8-bit only" : "\(title) is 8- or 10-bit; use TIFF, PNG or JPEG XL for 16-bit"
        default: return "\(title) does not offer \(bitDepth)-bit"
        }
    }
}

/// Output color spaces (ADR-052 item 1; S21 brief 2.3). Raw values are the schema 2 names.
public enum ExportColorSpace: String, Sendable, Hashable, Codable, CaseIterable {
    case srgb
    case displayP3
    case adobeRGB1998
    case rec2020
    case prophoto

    public var title: String {
        switch self {
        case .srgb: "sRGB"
        case .displayP3: "Display P3"
        case .adobeRGB1998: "Adobe RGB (1998)"
        case .rec2020: "Rec. 2020"
        case .prophoto: "ProPhoto RGB"
        }
    }
}

/// The exact encoding of an output raster's samples: the color space plus, for Rec. 2020, which
/// transfer curve (C21-12). ICC formats carry BT.2020 primaries with a **gamma 2.4** curve (as
/// decoded by macOS), tagged with TruongRoom's Rec.2020 (gamma 2.4) profile (ADR-110: the pixels
/// are Core Image's `itur_2020` encoding, whose own profile declares the BT.709 curve that literal
/// ICC readers apply and macOS does not); JPEG XL uses BT.2020 primaries with the **sRGB** curve,
/// because macOS 27 ImageIO decodes the BT.709 variant about 15/255 too bright (ADR-038 item 3).
/// The curve used is recorded per item. The raw value `rec2020-bt709` is the stored name and stays.
public enum OutputColorEncoding: String, Sendable, Hashable, Codable, CaseIterable {
    case srgb
    case displayP3
    case adobeRGB1998
    case rec2020BT709 = "rec2020-bt709"
    case rec2020SRGB = "rec2020-srgb"
    case prophoto

    public init(colorSpace: ExportColorSpace, format: ExportFormat) {
        switch colorSpace {
        case .srgb: self = .srgb
        case .displayP3: self = .displayP3
        case .adobeRGB1998: self = .adobeRGB1998
        case .rec2020: self = format == .jxl ? .rec2020SRGB : .rec2020BT709
        case .prophoto: self = .prophoto
        }
    }

    public var colorSpace: ExportColorSpace {
        switch self {
        case .srgb: .srgb
        case .displayP3: .displayP3
        case .adobeRGB1998: .adobeRGB1998
        case .rec2020BT709, .rec2020SRGB: .rec2020
        case .prophoto: .prophoto
        }
    }

    /// The transfer curve, as recorded in provenance.
    public var transferCurve: String {
        switch self {
        case .srgb, .displayP3, .rec2020SRGB: "sRGB"
        case .rec2020BT709: "gamma 2.4"
        case .adobeRGB1998: "gamma 563/256 (2.19921875)"
        case .prophoto: "gamma 1.8"
        }
    }
}

/// TIFF compression (S21 brief 2.1; ADR-045: uncompressed by default).
public enum ExportTIFFCompression: String, Sendable, Hashable, Codable, CaseIterable {
    case none
    case lzw
    case deflate

    public var title: String {
        switch self {
        case .none: "None"
        case .lzw: "LZW"
        case .deflate: "Deflate (ZIP)"
        }
    }
}

/// What metadata an output carries (document 32; ADR-045 item 2, ADR-052 item 2).
public enum ExportMetadataPolicy: String, Sendable, Hashable, Codable, CaseIterable {
    /// "Copyright and capture information, exclude location" (the default): the field allowlist of
    /// the S06 brief section 3.5. GPS and serial numbers are never written.
    case copyrightAndCapture
    /// "None except required color/orientation/dimensions".
    case requiredOnly
    /// "All supported metadata" (S21a): adds the extended capture fields, the original's IPTC
    /// text, and, because the user chose it deliberately (ADR-052 item 2), GPS location and body
    /// and lens serial numbers. "Exclude location" removes GPS and the IPTC location text again.
    case allSupported

    public var title: String {
        switch self {
        case .copyrightAndCapture: "Copyright and capture information, exclude location"
        case .requiredOnly: "None except required"
        case .allSupported: "All supported metadata"
        }
    }

    /// The schema 2 name (S21 brief 5.2: `none|copyrightCapture|all`).
    public var canonicalName: String {
        switch self {
        case .copyrightAndCapture: "copyrightCapture"
        case .requiredOnly: "none"
        case .allSupported: "all"
        }
    }

    public init?(canonicalName: String) {
        switch canonicalName {
        case "copyrightCapture", "copyrightAndCapture": self = .copyrightAndCapture
        case "none", "requiredOnly": self = .requiredOnly
        case "all", "allSupported": self = .allSupported
        default: return nil
        }
    }

    /// Selectable in this build (every policy since S21a).
    public var isAvailable: Bool { true }
}

/// The metadata part of the settings (schema 2 `metadata`; S21 brief 5.5). `excludeLocation` is
/// S21a's addition to the brief's listing (ADR-052 item 2 needs it to be part of the frozen settings).
public struct ExportMetadataSettings: Sendable, Hashable {
    public let policy: ExportMetadataPolicy
    /// Catalog keywords (S21e; All supported only): the photo's keywords as a flat list and a
    /// hierarchy, by each keyword's export flags (``ExportKeywordList``). Off by default.
    public let keywords: Bool
    /// `xmp:Rating` and `xmp:Label` from the catalog (All supported only).
    public let ratingLabel: Bool
    /// Remove GPS and the IPTC city, state/province, country and sublocation. Always true outside
    /// All supported, where location is never written.
    public let excludeLocation: Bool
    /// "Remove person info" (S21e; a privacy choice like "Exclude location"): a keyword marked as a
    /// person (`keywords.is_person`) contributes nothing to the exported keywords: not its name, not
    /// its synonyms, not a hierarchy path that contains it (``ExportKeywordList``). It matters only
    /// where keywords are written (All supported with the Keywords choice) and is true everywhere else.
    ///
    /// Canonical bytes: the key `removePersonInfo` is written **only as `false`** (people's names
    /// are written). Stored settings without the key, which is every job and preset written before
    /// this field existed, remove person info (``removePersonInfoWhenAbsent``), so no stored bytes
    /// and no settings hash changed when the field arrived.
    public let removePersonInfo: Bool

    public init(policy: ExportMetadataPolicy = .copyrightAndCapture, keywords: Bool = false, ratingLabel: Bool = false,
                excludeLocation: Bool = true, removePersonInfo: Bool = ExportMetadataSettings.removePersonInfoWhenAbsent) {
        self.policy = policy
        self.keywords = keywords
        self.ratingLabel = ratingLabel
        self.excludeLocation = excludeLocation
        self.removePersonInfo = removePersonInfo
    }

    /// The defaults of a policy: location and serial numbers are included only by All supported,
    /// and ratings and labels go with it. Keywords stay off until the user switches them on (the
    /// canonical bytes of the defaults are those of S21a).
    public static func defaults(for policy: ExportMetadataPolicy) -> ExportMetadataSettings {
        policy == .allSupported
            ? ExportMetadataSettings(policy: .allSupported, keywords: false, ratingLabel: true, excludeLocation: false)
                .with(keywords: keywordsDefaultUnderAllSupported)
            : ExportMetadataSettings(policy: policy)
    }

    /// Whether choosing All supported metadata starts with Keywords on (S21e). Off: the defaults'
    /// canonical bytes are S21a's. This constant is the one place to change if the product answer is
    /// "on, as Lightroom's All Metadata": the bytes and hash of the All supported defaults change with it.
    public static let keywordsDefaultUnderAllSupported = false

    /// Whether switching Keywords on starts with "Remove person info" on (S21e). On: the
    /// privacy-preserving default (Lightroom's export dialog has the same control). This constant is
    /// the one place to change if the product answer is "off"; settings with Keywords on then carry
    /// `"removePersonInfo":false` and other bytes than today's.
    public static let removePersonInfoDefault = true
    /// What stored settings without the key mean: person info is removed. Fixed (it is how every
    /// preset and job written before the field existed must read), whatever the default above is.
    public static let removePersonInfoWhenAbsent = true

    /// GPS and IPTC location text may be written.
    public var includesLocation: Bool { policy == .allSupported && !excludeLocation }
    /// Body and lens serial numbers may be written.
    public var includesSerialNumbers: Bool { policy == .allSupported }
    /// Catalog keywords are written (and with them the person choice applies).
    public var writesKeywords: Bool { policy == .allSupported && keywords }

    /// The same choice with Keywords switched on or off. Switching it on starts from
    /// ``removePersonInfoDefault``; without Keywords the person choice has nothing to act on.
    public func with(keywords include: Bool) -> ExportMetadataSettings {
        ExportMetadataSettings(policy: policy, keywords: include, ratingLabel: ratingLabel, excludeLocation: excludeLocation,
                               removePersonInfo: include ? (keywords ? removePersonInfo : Self.removePersonInfoDefault)
                                   : Self.removePersonInfoWhenAbsent)
    }

    public func with(ratingLabel include: Bool) -> ExportMetadataSettings {
        ExportMetadataSettings(policy: policy, keywords: keywords, ratingLabel: include, excludeLocation: excludeLocation,
                               removePersonInfo: removePersonInfo)
    }

    public func with(excludeLocation exclude: Bool) -> ExportMetadataSettings {
        ExportMetadataSettings(policy: policy, keywords: keywords, ratingLabel: ratingLabel, excludeLocation: exclude,
                               removePersonInfo: removePersonInfo)
    }

    public func with(removePersonInfo remove: Bool) -> ExportMetadataSettings {
        ExportMetadataSettings(policy: policy, keywords: keywords, ratingLabel: ratingLabel, excludeLocation: excludeLocation,
                               removePersonInfo: remove)
    }

    func normalized() -> ExportMetadataSettings {
        guard policy == .allSupported else { return ExportMetadataSettings(policy: policy) }
        // Without Keywords nothing of a person can be written: the choice is the stored default.
        return keywords ? self : with(removePersonInfo: Self.removePersonInfoWhenAbsent)
    }
}

/// Resize modes of schema 2 (S21 brief 3.2; S21b: `ResizeSpec.swift` holds their rules).
public enum ExportResizeMode: String, Sendable, Hashable, Codable, CaseIterable {
    case none, longEdge, shortEdge, widthHeight, dimensions, megapixels, percent
}

public enum ExportResizeUnit: String, Sendable, Hashable, Codable, CaseIterable {
    case px, `in`, cm
}

/// The `resize` object of schema 2 (S21b; the target-size rule and its limits are in
/// `ResizeSpec.swift`). `a` and `b` are the mode's values in `unit` (lengths) or megapixels or
/// percent; `ppi` converts inches and centimetres and is the resolution written into every file.
public struct ExportResizeSettings: Sendable, Hashable {
    public static let defaultPPI = 240

    public let mode: ExportResizeMode
    public let a: Decimal?
    public let b: Decimal?
    public let unit: ExportResizeUnit
    public let dontEnlarge: Bool
    public let ppi: Int

    public init(mode: ExportResizeMode = .none, a: Decimal? = nil, b: Decimal? = nil, unit: ExportResizeUnit = .px,
                dontEnlarge: Bool = true, ppi: Int = ExportResizeSettings.defaultPPI) {
        self.mode = mode
        self.a = a
        self.b = b
        self.unit = unit
        self.dontEnlarge = dontEnlarge
        self.ppi = ppi
    }

    /// Original size (the default).
    public static let original = ExportResizeSettings()
}

public enum ExportSharpeningMedium: String, Sendable, Hashable, Codable, CaseIterable {
    case none, screen, matte, glossy
}

public enum ExportSharpeningAmount: String, Sendable, Hashable, Codable, CaseIterable {
    case low, standard, high
}

/// The `sharpening` object of schema 2 (S21b: output sharpening after resize; off by default,
/// ADR-052 item 4). The numbers of each choice are in `ResizeSpec.swift`.
public struct ExportSharpeningSettings: Sendable, Hashable {
    public let medium: ExportSharpeningMedium
    public let amount: ExportSharpeningAmount

    public init(medium: ExportSharpeningMedium = .none, amount: ExportSharpeningAmount = .standard) {
        self.medium = medium
        self.amount = amount
    }

    public static let off = ExportSharpeningSettings()
}

// The `watermark` object of schema 2 is ``ExportWatermarkReference`` (S21c, WatermarkSpec.swift):
// the watermark's id, a frozen copy of its spec, the spec's hash and the image asset's hash.

/// The frozen output configuration of one export job: **settings schema 2** (S21 brief 5.2).
/// Its canonical sorted-key JSON is hashed into `settings_hash`; a job keeps a frozen copy, so
/// later changes to the panel or to a preset never change a queued or finished job (ADR-052 item 3).
///
///     {"bitDepth":8|10|16,"colorSpace":"srgb|displayP3|adobeRGB1998|rec2020|prophoto","effort":1-7|null,
///      "format":"jpeg|tiff|png|heic|avif|jxl","lossless":bool,
///      "metadata":{"excludeLocation":bool,"keywords":bool,"policy":"none|copyrightCapture|all","ratingLabel":bool
///                  [,"removePersonInfo":false]},    (S21e: written only as false; absent means person info is removed)
///      "quality":0-100|null,"resize":{"a":n|null,"b":n|null,"dontEnlarge":bool,"mode":"none|…","ppi":n,"unit":"px|in|cm"},
///      "schema":2,"sharpening":{"amount":"low|standard|high","medium":"none|screen|matte|glossy"},
///      "tiffCompression":"none|lzw|deflate"|null,"watermark":null|{…}}
///
/// A value built by the panel is always normalized (dependent fields follow the format). A value
/// decoded from stored bytes keeps exactly what was stored, and ``validate()`` names the field of
/// an invalid combination, so a crafted preset can never reach an encoder with, say, effort 9.
public struct ExportSettings: Sendable, Hashable {
    public static let schema = 2
    public static let srgbProfileID = "srgb-iec61966-2.1"
    public static let defaultQualityPercent = 90
    /// ADR-038 item 3: effort 9 measured 8.6 GiB on 32 MP; 7 is the cap at every size.
    public static let maximumJXLEffort = 7
    public static let defaultJXLEffort = 7
    public static let originalSize = "original"
    public static let noSharpening = "none"
    public static let stemTemplate = "{originalStem}"
    public static let createUnique = "createUnique"
    public static let uncompressed = "none"

    public let format: ExportFormat
    public let bitDepth: Int
    public let colorSpace: ExportColorSpace
    /// Lossy quality 0…100; nil when the output is lossless or the format has no quality.
    public let qualityPercent: Int?
    public let lossless: Bool
    /// JPEG XL effort 1…7; nil for every other format.
    public let effort: Int?
    /// TIFF only.
    public let tiffCompression: ExportTIFFCompression?
    public let resize: ExportResizeSettings
    public let sharpening: ExportSharpeningSettings
    public let metadata: ExportMetadataSettings
    public let watermark: ExportWatermarkReference?

    /// Exactly these values, unnormalized (decoders and tests; ``validate()`` judges them).
    public init(
        format: ExportFormat, bitDepth: Int, colorSpace: ExportColorSpace, qualityPercent: Int?, lossless: Bool, effort: Int?,
        tiffCompression: ExportTIFFCompression?, resize: ExportResizeSettings = .original, sharpening: ExportSharpeningSettings = .off,
        metadata: ExportMetadataSettings = ExportMetadataSettings(), watermark: ExportWatermarkReference? = nil
    ) {
        self.format = format
        self.bitDepth = bitDepth
        self.colorSpace = colorSpace
        self.qualityPercent = qualityPercent
        self.lossless = lossless
        self.effort = effort
        self.tiffCompression = tiffCompression
        self.resize = resize
        self.sharpening = sharpening
        self.metadata = metadata
        self.watermark = watermark
    }

    /// The defaults of a format (ADR-045, ADR-052) with a quality and a metadata policy: JPEG 8-bit
    /// sRGB; TIFF 16-bit sRGB uncompressed; PNG 8-bit sRGB; HEIC 8-bit sRGB; AVIF 8-bit Display P3;
    /// JPEG XL 8-bit sRGB, effort 7, lossy. Quality is clamped to 0…100 and dropped where the
    /// format has none.
    public init(format: ExportFormat, qualityPercent: Int? = ExportSettings.defaultQualityPercent,
                metadataPolicy: ExportMetadataPolicy = .copyrightAndCapture) {
        self = ExportSettings(
            format: format, bitDepth: format.defaultBitDepth, colorSpace: format.defaultColorSpace,
            qualityPercent: qualityPercent ?? Self.defaultQualityPercent, lossless: format.isAlwaysLossless,
            effort: format == .jxl ? Self.defaultJXLEffort : nil, tiffCompression: format == .tiff ? ExportTIFFCompression.none : nil,
            metadata: .defaults(for: metadataPolicy)
        ).normalized()
    }

    /// ADR-045 defaults: JPEG quality 90, copyright and capture metadata.
    public static let jpegDefault = ExportSettings(format: .jpeg)
    /// ADR-045: TIFF is 16-bit and uncompressed.
    public static let tiff16Default = ExportSettings(format: .tiff)

    public var metadataPolicy: ExportMetadataPolicy { metadata.policy }
    /// S06's profile identifier for sRGB; the schema 2 space name otherwise.
    public var colorProfile: String { colorSpace == .srgb ? Self.srgbProfileID : colorSpace.rawValue }
    public var compression: String { (tiffCompression ?? ExportTIFFCompression.none).rawValue }
    /// How the output's samples are encoded (the raster the renderer must produce).
    public var colorEncoding: OutputColorEncoding { OutputColorEncoding(colorSpace: colorSpace, format: format) }
    /// The depth of the raster handed to the encoder: 8, or 16 for 10- and 16-bit outputs.
    public var rasterBitDepth: Int { bitDepth > 8 ? 16 : 8 }
    /// The lossy quality the encoder receives (0.0…1.0); AVIF never gets 1.0 (ADR-038).
    public var imageIOQuality: Double? {
        qualityPercent.map { Double(min($0, format.maximumEncodedQualityPercent)) / 100 }
    }
    /// The identity path of S06: original size, no sharpening, no watermark (S21 brief 3.1).
    public var isOutputStageIdentity: Bool {
        resize.mode == ExportResizeMode.none && sharpening.medium == ExportSharpeningMedium.none && watermark == nil
    }

    // MARK: Editing (the panel)

    /// The same settings with every dependent field made valid for the format: an unavailable depth
    /// or space falls back to the format's default, quality exists only for lossy output (0…100;
    /// 0…99 for AVIF), effort only for JPEG XL (clamped to 1…7), TIFF compression only for TIFF.
    public func normalized() -> ExportSettings {
        let depth = format.bitDepths.contains(bitDepth) ? bitDepth : format.defaultBitDepth
        let space = format.colorSpaces(bitDepth: depth).contains(colorSpace) ? colorSpace : format.defaultColorSpace
        let isLossless = format.isAlwaysLossless || (format.offersLosslessChoice && lossless)
        // AVIF never encodes quality 100 (ADR-038): the panel's value is what is written (≤ 99).
        let quality: Int? = format.hasQuality && !isLossless
            ? min(format.maximumEncodedQualityPercent, max(0, qualityPercent ?? Self.defaultQualityPercent)) : nil
        let clampedEffort: Int? = format.effortRange.map { min($0.upperBound, max($0.lowerBound, effort ?? Self.defaultJXLEffort)) }
        var compression: ExportTIFFCompression?
        if format == .tiff {
            let wanted = tiffCompression ?? ExportTIFFCompression.none
            compression = format.qualifiedTIFFCompressions.contains(wanted) ? wanted : ExportTIFFCompression.none
        }
        return ExportSettings(
            format: format, bitDepth: depth, colorSpace: space, qualityPercent: quality, lossless: isLossless, effort: clampedEffort,
            tiffCompression: compression, resize: resize.normalized(), sharpening: sharpening.normalized(),
            metadata: metadata.normalized(), watermark: watermark
        )
    }

    /// Another format, keeping the quality and the metadata choice. A depth or a color space the
    /// user changed away from the old format's default is kept when the new format offers it;
    /// otherwise the new format's own defaults apply (TIFF 16-bit, ADR-045; AVIF Display P3,
    /// ADR-038). A kept space that needs the current depth (ProPhoto at 16-bit) keeps that depth.
    public func with(format newFormat: ExportFormat) -> ExportSettings {
        guard newFormat != format else { return self }
        let keepsSpace = colorSpace != format.defaultColorSpace
        let space = keepsSpace ? colorSpace : newFormat.defaultColorSpace
        var depth = newFormat.defaultBitDepth
        if bitDepth != format.defaultBitDepth, newFormat.bitDepths.contains(bitDepth) { depth = bitDepth }
        if keepsSpace, !newFormat.colorSpaces(bitDepth: depth).contains(space), newFormat.bitDepths.contains(bitDepth),
           newFormat.colorSpaces(bitDepth: bitDepth).contains(space) {
            depth = bitDepth
        }
        return ExportSettings(
            format: newFormat, bitDepth: depth, colorSpace: space, qualityPercent: qualityPercent ?? Self.defaultQualityPercent,
            lossless: false, effort: effort, tiffCompression: tiffCompression, resize: resize, sharpening: sharpening, metadata: metadata,
            watermark: watermark
        ).normalized()
    }

    public func with(bitDepth newDepth: Int) -> ExportSettings {
        ExportSettings(format: format, bitDepth: newDepth, colorSpace: colorSpace, qualityPercent: qualityPercent, lossless: lossless,
                       effort: effort, tiffCompression: tiffCompression, resize: resize, sharpening: sharpening, metadata: metadata,
                       watermark: watermark).normalized()
    }

    public func with(colorSpace newSpace: ExportColorSpace) -> ExportSettings {
        ExportSettings(format: format, bitDepth: bitDepth, colorSpace: newSpace, qualityPercent: qualityPercent, lossless: lossless,
                       effort: effort, tiffCompression: tiffCompression, resize: resize, sharpening: sharpening, metadata: metadata,
                       watermark: watermark).normalized()
    }

    public func with(qualityPercent newQuality: Int) -> ExportSettings {
        ExportSettings(format: format, bitDepth: bitDepth, colorSpace: colorSpace, qualityPercent: newQuality, lossless: lossless,
                       effort: effort, tiffCompression: tiffCompression, resize: resize, sharpening: sharpening, metadata: metadata,
                       watermark: watermark).normalized()
    }

    public func with(lossless newLossless: Bool) -> ExportSettings {
        ExportSettings(format: format, bitDepth: bitDepth, colorSpace: colorSpace, qualityPercent: qualityPercent, lossless: newLossless,
                       effort: effort, tiffCompression: tiffCompression, resize: resize, sharpening: sharpening, metadata: metadata,
                       watermark: watermark).normalized()
    }

    public func with(effort newEffort: Int) -> ExportSettings {
        ExportSettings(format: format, bitDepth: bitDepth, colorSpace: colorSpace, qualityPercent: qualityPercent, lossless: lossless,
                       effort: newEffort, tiffCompression: tiffCompression, resize: resize, sharpening: sharpening, metadata: metadata,
                       watermark: watermark).normalized()
    }

    public func with(tiffCompression newCompression: ExportTIFFCompression) -> ExportSettings {
        ExportSettings(format: format, bitDepth: bitDepth, colorSpace: colorSpace, qualityPercent: qualityPercent, lossless: lossless,
                       effort: effort, tiffCompression: newCompression, resize: resize, sharpening: sharpening, metadata: metadata,
                       watermark: watermark).normalized()
    }

    /// S21b: another size choice (mode, values, unit, Don't enlarge, resolution).
    public func with(resize newResize: ExportResizeSettings) -> ExportSettings {
        ExportSettings(format: format, bitDepth: bitDepth, colorSpace: colorSpace, qualityPercent: qualityPercent, lossless: lossless,
                       effort: effort, tiffCompression: tiffCompression, resize: newResize, sharpening: sharpening, metadata: metadata,
                       watermark: watermark).normalized()
    }

    /// S21c: another watermark (nil: none). The reference carries a frozen copy of the spec.
    public func with(watermark newWatermark: ExportWatermarkReference?) -> ExportSettings {
        ExportSettings(format: format, bitDepth: bitDepth, colorSpace: colorSpace, qualityPercent: qualityPercent, lossless: lossless,
                       effort: effort, tiffCompression: tiffCompression, resize: resize, sharpening: sharpening, metadata: metadata,
                       watermark: newWatermark).normalized()
    }

    /// S21b: another output-sharpening choice.
    public func with(sharpening newSharpening: ExportSharpeningSettings) -> ExportSettings {
        ExportSettings(format: format, bitDepth: bitDepth, colorSpace: colorSpace, qualityPercent: qualityPercent, lossless: lossless,
                       effort: effort, tiffCompression: tiffCompression, resize: resize, sharpening: newSharpening, metadata: metadata,
                       watermark: watermark).normalized()
    }

    public func with(metadata newMetadata: ExportMetadataSettings) -> ExportSettings {
        ExportSettings(format: format, bitDepth: bitDepth, colorSpace: colorSpace, qualityPercent: qualityPercent, lossless: lossless,
                       effort: effort, tiffCompression: tiffCompression, resize: resize, sharpening: sharpening, metadata: newMetadata,
                       watermark: watermark).normalized()
    }

    // MARK: Validation

    /// Refuses what no encoder of this build may be asked for (S21 brief 2.1 "Capabilities";
    /// T21-2). An invalid combination is `invalidInput` and names its field; a field that belongs
    /// to a later slice (TIFF compression not yet qualified) is `unsupportedOperation`.
    /// Never a silent substitution. S21b: a resize choice is judged here (`invalidInput` naming
    /// `resize.<field>`); sizes that depend on the photo are judged per photo at preflight and
    /// again at render. S21c: a watermark is judged by ``ExportWatermarkReference/validationProblem()``
    /// (`invalidInput` naming `watermark.<field>`).
    public func validate() throws(PhotoError) {
        if let failure = validationFailure() { throw failure }
    }

    /// The first refusal of ``validate()``, or nil.
    public func validationFailure() -> PhotoError? {
        func invalid(_ field: String, _ reason: String) -> PhotoError {
            PhotoError(.invalidInput, safeDiagnostic: "export settings field \(field): \(reason)")
        }
        func later(_ field: String, _ reason: String) -> PhotoError {
            PhotoError(.unsupportedOperation, safeDiagnostic: "export settings field \(field): \(reason)")
        }
        if let refusal = format.refusal(bitDepth: bitDepth) { return invalid("bitDepth", refusal) }
        if let refusal = format.refusal(colorSpace: colorSpace, bitDepth: bitDepth) { return invalid("colorSpace", refusal) }
        if format.isAlwaysLossless {
            if !lossless { return invalid("lossless", "\(format.title) is always lossless") }
        } else if lossless, !format.offersLosslessChoice {
            return invalid("lossless", format == .avif
                ? "AVIF has no lossless mode; use JPEG XL, TIFF or PNG" : "\(format.title) has no lossless mode")
        }
        if format.hasQuality, !lossless {
            guard let quality = qualityPercent, (0...100).contains(quality) else { return invalid("quality", "must be 0…100") }
        } else if qualityPercent != nil {
            return invalid("quality", "a lossless output has no quality")
        }
        if let range = format.effortRange {
            guard let effort else { return invalid("effort", "JPEG XL needs an effort of \(range.lowerBound)…\(range.upperBound)") }
            guard range.contains(effort) else {
                return invalid("effort", "JPEG XL effort is limited to \(range.lowerBound)…\(range.upperBound) on this Mac (got \(effort))")
            }
        } else if effort != nil {
            return invalid("effort", "\(format.title) has no effort setting")
        }
        if format == .tiff {
            guard let compression = tiffCompression else { return invalid("tiffCompression", "TIFF needs a compression choice") }
            guard format.qualifiedTIFFCompressions.contains(compression) else {
                return later("tiffCompression", "\(compression.title) is not qualified in this build yet")
            }
        } else if tiffCompression != nil {
            return invalid("tiffCompression", "only TIFF has a compression setting")
        }
        if let problem = resize.validationProblem() { return invalid("resize.\(problem.field)", problem.reason) }
        // S21c: every field of watermark spec v1 is implemented, so a problem is an invalid value.
        if let watermark, let problem = watermark.validationProblem() { return invalid("watermark.\(problem.field)", problem.reason) }
        if metadata.policy != .allSupported {
            // S21e: keywords are written only with All supported metadata, like ratings and labels.
            guard !metadata.keywords else {
                return invalid("metadata.keywords", "keywords are written only with All supported metadata")
            }
            guard !metadata.ratingLabel, metadata.excludeLocation else {
                return invalid("metadata", "location, ratings and labels are written only with All supported metadata")
            }
        }
        // S21e: person info can be kept only where keywords are written (never by a crafted preset elsewhere).
        if !metadata.removePersonInfo, !metadata.writesKeywords {
            return invalid("metadata.removePersonInfo", "person info is kept only where keywords are written")
        }
        return nil
    }

    /// The first problem as text, or nil (the panel's explanation).
    public var validationProblem: String? { validationFailure()?.safeDiagnostic }

    // MARK: Canonical bytes

    /// The canonical (sorted-key) schema 2 bytes hashed into `settings_hash`.
    public func canonicalBytes() throws(PhotoError) -> Data {
        try CanonicalJSON.encode(self)
    }
}

extension ExportSettings: Codable {
    enum CodingKeys: String, CodingKey {
        case bitDepth, colorSpace, effort, format, lossless, metadata, quality, resize, schema, sharpening, tiffCompression, watermark
        // S06's stored panel shape (format, qualityPercent, metadataPolicy), read only.
        case qualityPercent, metadataPolicy
    }

    enum MetadataKeys: String, CodingKey { case excludeLocation, keywords, policy, ratingLabel, removePersonInfo }
    enum ResizeKeys: String, CodingKey { case a, b, dontEnlarge, mode, ppi, unit }
    enum SharpeningKeys: String, CodingKey { case amount, medium }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let format = try container.decode(ExportFormat.self, forKey: .format)
        guard container.contains(.schema) else {
            // S06's stored shape: {format, qualityPercent?, metadataPolicy}.
            self.init(
                format: format, qualityPercent: try container.decodeIfPresent(Int.self, forKey: .qualityPercent),
                metadataPolicy: try container.decodeIfPresent(ExportMetadataPolicy.self, forKey: .metadataPolicy) ?? .copyrightAndCapture
            )
            return
        }
        let schema = try container.decode(Int.self, forKey: .schema)
        guard schema == Self.schema else {
            throw DecodingError.dataCorruptedError(forKey: .schema, in: container, debugDescription: "unsupported export settings schema")
        }
        let metadataContainer = try container.nestedContainer(keyedBy: MetadataKeys.self, forKey: .metadata)
        guard let policy = ExportMetadataPolicy(canonicalName: try metadataContainer.decode(String.self, forKey: .policy)) else {
            throw DecodingError.dataCorruptedError(forKey: .policy, in: metadataContainer, debugDescription: "unknown metadata policy")
        }
        let metadata = ExportMetadataSettings(
            policy: policy, keywords: try metadataContainer.decode(Bool.self, forKey: .keywords),
            ratingLabel: try metadataContainer.decode(Bool.self, forKey: .ratingLabel),
            excludeLocation: try metadataContainer.decodeIfPresent(Bool.self, forKey: .excludeLocation) ?? true,
            // S21e: absent (everything stored before the field existed) reads as "remove person info".
            removePersonInfo: try metadataContainer.decodeIfPresent(Bool.self, forKey: .removePersonInfo)
                ?? ExportMetadataSettings.removePersonInfoWhenAbsent
        )
        let resizeContainer = try container.nestedContainer(keyedBy: ResizeKeys.self, forKey: .resize)
        let resize = ExportResizeSettings(
            mode: try resizeContainer.decode(ExportResizeMode.self, forKey: .mode),
            a: try resizeContainer.decodeIfPresent(Decimal.self, forKey: .a).map(ExportResizeSettings.snapped),
            b: try resizeContainer.decodeIfPresent(Decimal.self, forKey: .b).map(ExportResizeSettings.snapped),
            unit: try resizeContainer.decode(ExportResizeUnit.self, forKey: .unit),
            dontEnlarge: try resizeContainer.decode(Bool.self, forKey: .dontEnlarge), ppi: try resizeContainer.decode(Int.self, forKey: .ppi)
        )
        let sharpeningContainer = try container.nestedContainer(keyedBy: SharpeningKeys.self, forKey: .sharpening)
        let sharpening = ExportSharpeningSettings(
            medium: try sharpeningContainer.decode(ExportSharpeningMedium.self, forKey: .medium),
            amount: try sharpeningContainer.decode(ExportSharpeningAmount.self, forKey: .amount)
        )
        var watermark: ExportWatermarkReference?
        if container.contains(.watermark), try !container.decodeNil(forKey: .watermark) {
            watermark = try container.decode(ExportWatermarkReference.self, forKey: .watermark)
        }
        self.init(
            format: format, bitDepth: try container.decode(Int.self, forKey: .bitDepth),
            colorSpace: try container.decode(ExportColorSpace.self, forKey: .colorSpace),
            qualityPercent: try container.decodeIfPresent(Int.self, forKey: .quality), lossless: try container.decode(Bool.self, forKey: .lossless),
            effort: try container.decodeIfPresent(Int.self, forKey: .effort),
            tiffCompression: try container.decodeIfPresent(ExportTIFFCompression.self, forKey: .tiffCompression),
            resize: resize, sharpening: sharpening, metadata: metadata, watermark: watermark
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(bitDepth, forKey: .bitDepth)
        try container.encode(colorSpace, forKey: .colorSpace)
        if let effort { try container.encode(effort, forKey: .effort) } else { try container.encodeNil(forKey: .effort) }
        try container.encode(format, forKey: .format)
        try container.encode(lossless, forKey: .lossless)
        var metadataContainer = container.nestedContainer(keyedBy: MetadataKeys.self, forKey: .metadata)
        try metadataContainer.encode(metadata.excludeLocation, forKey: .excludeLocation)
        try metadataContainer.encode(metadata.keywords, forKey: .keywords)
        try metadataContainer.encode(metadata.policy.canonicalName, forKey: .policy)
        try metadataContainer.encode(metadata.ratingLabel, forKey: .ratingLabel)
        // S21e: written only when it differs from what an absent key means, so settings that remove
        // person info (the default, and everything without Keywords) keep their earlier bytes.
        if metadata.removePersonInfo != ExportMetadataSettings.removePersonInfoWhenAbsent {
            try metadataContainer.encode(metadata.removePersonInfo, forKey: .removePersonInfo)
        }
        if let qualityPercent { try container.encode(qualityPercent, forKey: .quality) } else { try container.encodeNil(forKey: .quality) }
        var resizeContainer = container.nestedContainer(keyedBy: ResizeKeys.self, forKey: .resize)
        if let a = resize.a { try resizeContainer.encode(a, forKey: .a) } else { try resizeContainer.encodeNil(forKey: .a) }
        if let b = resize.b { try resizeContainer.encode(b, forKey: .b) } else { try resizeContainer.encodeNil(forKey: .b) }
        try resizeContainer.encode(resize.dontEnlarge, forKey: .dontEnlarge)
        try resizeContainer.encode(resize.mode, forKey: .mode)
        try resizeContainer.encode(resize.ppi, forKey: .ppi)
        try resizeContainer.encode(resize.unit, forKey: .unit)
        try container.encode(Self.schema, forKey: .schema)
        var sharpeningContainer = container.nestedContainer(keyedBy: SharpeningKeys.self, forKey: .sharpening)
        try sharpeningContainer.encode(sharpening.amount, forKey: .amount)
        try sharpeningContainer.encode(sharpening.medium, forKey: .medium)
        if let tiffCompression { try container.encode(tiffCompression, forKey: .tiffCompression) } else { try container.encodeNil(forKey: .tiffCompression) }
        if let watermark {
            try container.encode(watermark, forKey: .watermark)
        } else {
            try container.encodeNil(forKey: .watermark)
        }
    }
}

/// Which recipe a changed draft row exports (U6-9; ADR-045 item 5).
public enum ExportRecipeChoice: String, Sendable, Hashable, Codable {
    /// The current Saved head (the default).
    case currentSaved
    /// The revision captured when the photo was added to the draft (revisions are immutable and
    /// never pruned in R1, docs/30).
    case asAdded
}
