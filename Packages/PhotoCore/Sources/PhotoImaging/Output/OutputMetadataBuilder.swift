import CoreGraphics
import Foundation
import ImageIO
import PhotoContracts
import PhotoDomain
import PhotoParsers

/// Reads the metadata an output may carry from an original through ImageIO (properties only, no
/// pixels; S06 brief 3.5; S21 brief 5.5; ADR-045 item 2, ADR-052 item 2):
///
/// - "Copyright and capture information, exclude location" (default): TIFF Make, Model, Artist,
///   Copyright; Exif DateTimeOriginal (+ SubsecTimeOriginal), ExposureTime, FNumber, FocalLength,
///   FocalLenIn35mmFilm, LensMake, LensModel and ISO when present;
/// - "None except required": nothing but Software (the encoder writes orientation, size and the
///   color tag);
/// - "All supported metadata": the above plus the extended capture fields (exposure program,
///   metering, flash, white-balance mode, exposure bias, lens specification), the body and lens
///   serial numbers, the capture location, and the original's own IPTC title, caption, creator
///   and location text. "Exclude location" removes GPS **and** the IPTC city, state/province,
///   country and sublocation.
///
/// S21e: "the original's" creator, copyright and caption are the values the Library's Metadata
/// panel shows as "from file" (``FileDescriptiveValue``): the IPTC by-lines (joined), copyright
/// notice and caption when the file has them, else TIFF Artist, Copyright and ImageDescription. A
/// file that declares only the TIFF/Exif value gives exactly what it gave before. The caption may
/// be as long as the catalog accepts (2,000 characters); one over IPTC-IIM's 2,000 bytes is carried
/// as XMP only (``OutputExtendedMetadata/xmpDescription``).
///
/// MakerNotes, thumbnails and RAW offsets are never read. Under the first two policies
/// ``OutputMetadata/extended`` is nil, so no encoder can write GPS or a serial number. Capture
/// fields the source does not provide are listed in `unavailable` (the Metadata section shows
/// them; docs/32:61). This reader gives the **original's** side only. The catalog's values (S19c:
/// title, caption, creator, copyright, location text, keywords) are laid over it per item by
/// ``OutputMetadata/applying(_:settings:)`` (S21e), from the item's frozen revision.
public struct OutputMetadataBuilder: OutputMetadataReader {
    /// Capture fields the Metadata section reports when the original lacks them.
    static let reportedCaptureFields = ["Make", "Model", "DateTimeOriginal", "ExposureTime", "FNumber", "FocalLength", "ISO", "LensModel"]

    public init() {}

    public func read(sourceAt url: URL, policy: ExportMetadataPolicy, software: String) -> OutputMetadata {
        read(sourceAt: url, settings: .defaults(for: policy), software: software)
    }

    public func read(sourceAt url: URL, settings: ExportMetadataSettings, software: String) -> OutputMetadata {
        guard settings.policy != .requiredOnly else { return .requiredOnly(software: software) }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any]
        else {
            var empty = OutputMetadata(software: software)
            empty.unavailable = Self.reportedCaptureFields
            return empty
        }
        return Self.metadata(from: properties, settings: settings, software: software)
    }

    /// Pure mapping from an ImageIO property dictionary under a metadata choice.
    static func metadata(from properties: [CFString: Any], settings: ExportMetadataSettings, software: String) -> OutputMetadata {
        guard settings.policy != .requiredOnly else { return .requiredOnly(software: software) }
        var result = Self.metadata(from: properties, software: software)
        if settings.policy == .allSupported {
            result.extended = Self.extended(from: properties, includeLocation: settings.includesLocation)
        }
        return result
    }

    /// Pure mapping of the copyright-and-capture allowlist (tested with synthetic dictionaries).
    static func metadata(from properties: [CFString: Any], software: String) -> OutputMetadata {
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let iptc = properties[kCGImagePropertyIPTCDictionary] as? [CFString: Any] ?? [:]
        var metadata = OutputMetadata(software: software)
        metadata.make = text(tiff[kCGImagePropertyTIFFMake])
        metadata.model = text(tiff[kCGImagePropertyTIFFModel])
        // S21e: the file's creator and copyright as the Metadata panel shows them: IPTC first, else
        // TIFF. Without an IPTC value this is `text(tiff[…])`, exactly as before.
        metadata.artist = text(FileDescriptiveValue.preferred(iptc: declared(iptc[kCGImagePropertyIPTCByline]),
                                                              exif: tiff[kCGImagePropertyTIFFArtist] as? String))
        metadata.copyright = text(FileDescriptiveValue.preferred(iptc: declared(iptc[kCGImagePropertyIPTCCopyrightNotice]),
                                                                 exif: tiff[kCGImagePropertyTIFFCopyright] as? String))
        metadata.dateTimeOriginal = text(exif[kCGImagePropertyExifDateTimeOriginal])
        metadata.subsecTimeOriginal = text(exif[kCGImagePropertyExifSubsecTimeOriginal])
        metadata.exposureTime = positive(exif[kCGImagePropertyExifExposureTime])
        metadata.fNumber = positive(exif[kCGImagePropertyExifFNumber])
        metadata.focalLength = positive(exif[kCGImagePropertyExifFocalLength])
        metadata.focalLengthIn35mmFilm = positive(exif[kCGImagePropertyExifFocalLenIn35mmFilm]).map { Int($0.rounded()) }
        metadata.lensMake = text(exif[kCGImagePropertyExifLensMake])
        metadata.lensModel = text(exif[kCGImagePropertyExifLensModel])
        // ISOSpeedRatings[0]; CR3 exposes ISOSpeed / RecommendedExposureIndex on macOS 27 (S03).
        let isoCandidates: [Double?] = [
            (exif[kCGImagePropertyExifISOSpeedRatings] as? [Any])?.first.flatMap { positive($0) },
            positive(exif[kCGImagePropertyExifISOSpeed]),
            positive(exif[kCGImagePropertyExifRecommendedExposureIndex]),
        ]
        metadata.iso = isoCandidates.compactMap { $0 }.first.map { Int($0.rounded()) }
        var missing: [String] = []
        if metadata.make == nil { missing.append("Make") }
        if metadata.model == nil { missing.append("Model") }
        if metadata.dateTimeOriginal == nil { missing.append("DateTimeOriginal") }
        if metadata.exposureTime == nil { missing.append("ExposureTime") }
        if metadata.fNumber == nil { missing.append("FNumber") }
        if metadata.focalLength == nil { missing.append("FocalLength") }
        if metadata.iso == nil { missing.append("ISO") }
        if metadata.lensModel == nil { missing.append("LensModel") }
        metadata.unavailable = missing
        return metadata
    }

    /// The All-supported additions. With `includeLocation` false, GPS is not read at all and the
    /// IPTC text loses its city, state/province, country, country code and sublocation.
    static func extended(from properties: [CFString: Any], includeLocation: Bool) -> OutputExtendedMetadata {
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let aux = properties[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] ?? [:]
        var result = OutputExtendedMetadata()
        result.bodySerialNumber = text(exif[kCGImagePropertyExifBodySerialNumber]) ?? text(aux[kCGImagePropertyExifAuxSerialNumber])
        result.lensSerialNumber = text(exif[kCGImagePropertyExifLensSerialNumber]) ?? text(aux[kCGImagePropertyExifAuxLensSerialNumber])
        result.exposureProgram = code(exif[kCGImagePropertyExifExposureProgram], in: 0...9)
        result.meteringMode = code(exif[kCGImagePropertyExifMeteringMode], in: 0...255)
        result.flash = code(exif[kCGImagePropertyExifFlash], in: 0...255)
        result.whiteBalance = code(exif[kCGImagePropertyExifWhiteBalance], in: 0...1)
        if let bias = number(exif[kCGImagePropertyExifExposureBiasValue]), abs(bias) <= 20 { result.exposureBias = bias }
        if let values = exif[kCGImagePropertyExifLensSpecification] as? [Any], values.count == 4 {
            let numbers = values.compactMap { number($0) }
            if numbers.count == 4, numbers.allSatisfy({ $0 >= 0 }) { result.lensSpecification = numbers }
        }
        if includeLocation, let gps = properties[kCGImagePropertyGPSDictionary] as? [CFString: Any] {
            result.location = Self.location(from: gps)
        }
        // S21e: the caption is the IPTC one, else TIFF ImageDescription (the Metadata panel's rule), so
        // the IPTC text is assembled even for a file without an IPTC dictionary.
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        do {
            let iptc = properties[kCGImagePropertyIPTCDictionary] as? [CFString: Any] ?? [:]
            var value = OutputIPTC()
            value.title = text(iptc[kCGImagePropertyIPTCObjectName])
            let caption = Self.caption(FileDescriptiveValue.preferred(iptc: declared(iptc[kCGImagePropertyIPTCCaptionAbstract]),
                                                                      exif: tiff[kCGImagePropertyTIFFImageDescription] as? String))
            if let caption, !ExportDescriptiveLimits.captionFitsIIM(caption) {
                result.xmpDescription = caption
            } else {
                value.caption = caption
            }
            if let names = iptc[kCGImagePropertyIPTCByline] as? [Any] {
                value.creators = Array(names.compactMap { text($0) }.prefix(16))
            } else if let name = text(iptc[kCGImagePropertyIPTCByline]) {
                value.creators = [name]
            }
            value.city = text(iptc[kCGImagePropertyIPTCCity])
            value.provinceState = text(iptc[kCGImagePropertyIPTCProvinceState])
            value.country = text(iptc[kCGImagePropertyIPTCCountryPrimaryLocationName])
            value.countryCode = text(iptc[kCGImagePropertyIPTCCountryPrimaryLocationCode])
            value.sublocation = text(iptc[kCGImagePropertyIPTCSubLocation])
            if !includeLocation { value = value.removingLocation() }
            if !value.isEmpty { result.iptc = value }
        }
        // S21e: the IPTC-IIM rule every field shares with the caption: a value of the original that is
        // longer than its IPTC-IIM dataset bound is carried by XMP only, whole (never cut by a writer).
        result.carryOverIIMBoundsInXMPOnly()
        return result
    }

    /// A location from ImageIO's GPS dictionary (unsigned degrees plus N/S and E/W references).
    static func location(from gps: [CFString: Any]) -> OutputLocation? {
        guard let latitude = number(gps[kCGImagePropertyGPSLatitude]), let longitude = number(gps[kCGImagePropertyGPSLongitude]),
              (0...90).contains(abs(latitude)), (0...180).contains(abs(longitude))
        else { return nil }
        let south = (gps[kCGImagePropertyGPSLatitudeRef] as? String)?.uppercased() == "S"
        let west = (gps[kCGImagePropertyGPSLongitudeRef] as? String)?.uppercased() == "W"
        var result = OutputLocation(latitude: south ? -abs(latitude) : abs(latitude), longitude: west ? -abs(longitude) : abs(longitude))
        if let altitude = number(gps[kCGImagePropertyGPSAltitude]), abs(altitude) < 100_000 {
            let below = number(gps[kCGImagePropertyGPSAltitudeRef]) == 1
            result.altitude = below ? -abs(altitude) : abs(altitude)
        }
        result.dateStamp = text(gps[kCGImagePropertyGPSDateStamp])
        result.timeStamp = text(gps[kCGImagePropertyGPSTimeStamp])
        if let direction = number(gps[kCGImagePropertyGPSImgDirection]), direction >= 0, direction < 360 {
            result.imageDirection = direction
            result.imageDirectionReference = (gps[kCGImagePropertyGPSImgDirectionRef] as? String)?.uppercased() == "M" ? "M" : "T"
        }
        return result
    }

    static func text(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        guard !trimmed.isEmpty, trimmed.utf8.count <= 1024 else { return nil }
        return trimmed
    }

    /// S21e: a caption, trimmed like ``text(_:)`` but bounded by the catalog's own caption limit
    /// (2,000 Unicode scalars) instead of 1,024 bytes; a longer one is not written (never shortened).
    static func caption(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        guard !trimmed.isEmpty, trimmed.unicodeScalars.count <= ExportDescriptiveLimits.maximumCaptionScalars else { return nil }
        return trimmed
    }

    /// The raw text a file declares under an IPTC key: the string, or repeatable values joined as the
    /// Metadata panel shows them; nil when the key is absent. Exactly the import reader's reading
    /// (`ImageIOMetadataReader.embeddedDescriptive`); which of IPTC and TIFF is the file's value,
    /// and that a blank IPTC value counts as absent, is ``FileDescriptiveValue/preferred(iptc:exif:)``
    /// for both readers.
    static func declared(_ value: Any?) -> String? {
        switch value {
        case let string as String: return string
        case let list as [Any]: return FileDescriptiveValue.joined(list.compactMap { $0 as? String })
        default: return nil
        }
    }

    /// A finite number (any sign).
    static func number(_ value: Any?) -> Double? {
        let number: Double?
        switch value {
        case let value as Double: number = value
        case let value as Int: number = Double(value)
        case let value as NSNumber: number = value.doubleValue
        default: number = nil
        }
        guard let number, number.isFinite else { return nil }
        return number
    }

    static func positive(_ value: Any?) -> Double? {
        guard let parsed = Self.number(value), parsed > 0 else { return nil }
        return parsed
    }

    /// A small integer code within `range` (Exif enumerations).
    static func code(_ value: Any?, in range: ClosedRange<Int>) -> Int? {
        guard let parsed = Self.number(value), parsed == parsed.rounded(), abs(parsed) < 1_000_000, range.contains(Int(parsed)) else { return nil }
        return Int(parsed)
    }
}

/// XMP for the outputs (S21 brief 2.4).
///
/// - ImageIO formats: the TIFF/Exif/IPTC/GPS property dictionaries carry everything ImageIO maps
///   itself; XMP is added only for what has no property key: `xmp:Rating` and `xmp:Label` (the
///   "both" path Q17 measured). Without them no XMP object is passed, which keeps the S06 path.
/// - JPEG XL: libjxl takes an `xml ` box from us, so the whole packet is built here from the same
///   filtered ``OutputMetadata`` and serialized by ImageIO (`CGImageMetadataCreateXMPData`).
/// - S21e, All supported metadata only, and only for an output that takes something from the
///   catalog (``OutputMetadata/catalogFields``): the catalog's values are also set in the XMP object
///   itself, through the same property mapping ImageIO uses for its IPTC dictionary (title
///   `dc:title`, caption `dc:description`, creator `dc:creator`, copyright `dc:rights`, keywords
///   `dc:subject`, the location text in the `photoshop:`/`Iptc4xmpCore:` properties ImageIO maps
///   them to), plus `lr:hierarchicalSubject`, which has no property key. XMP holds a value whole
///   where IPTC-IIM has short field bounds, and it is the carrier every format has. An output that
///   takes nothing from the catalog gets exactly the object it got before.
/// - A caption over IPTC-IIM's 2,000 bytes (the catalog's, or the original's own) is in no property
///   dictionary: it is set here as `dc:description` only, whole (``OutputExtendedMetadata/xmpDescription``).
///   Every other IPTC value that is too long for its IPTC-IIM dataset follows the same rule
///   (``OutputExtendedMetadata/xmpOnly``): set here, whole, and absent from the IPTC dictionary.
/// - Batch B1-J (ADR-096 item 3): a JPEG or TIFF whose XMP holds such values gets this object as
///   the export's own packet (``jpegSegments(_:operations:)``, ``tiffPacket(_:operations:)``), never
///   as an ImageIO XMP object, so its IPTC-IIM is the bounded IPTC dictionary alone (`IPTCIIM`).
/// - Nothing is dropped silently (S21e, decision 4). A value whose only carrier is this XMP (rating,
///   label, the catalog's values, every XMP-only value, and in a JPEG XL packet all IPTC text) that
///   ImageIO refuses to set, a failed `lr:` namespace registration and a packet that does not
///   serialize throw ``OutputMetadata/metadataNotWritten(_:)`` ("metadata could not be written:
///   <field>"): the item fails before anything is promoted. The TIFF/Exif values of a JPEG XL packet
///   are duplicates of the `Exif` box, so a refusal of one of those leaves the output complete and
///   stays tolerated, as before.
enum OutputXMP {
    static let lightroomNamespace = "http://ns.adobe.com/lightroom/1.0/"
    static let lightroomPrefix = "lr"

    /// The ImageIO calls the builder makes. Tests replace one of them to prove that a refused value,
    /// a failed registration or a nil serialization fails the item with its typed reason.
    struct Operations {
        var setProperty: (CGMutableImageMetadata, CFString, CFString, CFTypeRef) -> Bool = {
            CGImageMetadataSetValueMatchingImageProperty($0, $1, $2, $3)
        }
        var setPath: (CGMutableImageMetadata, CFString, CFTypeRef) -> Bool = { CGImageMetadataSetValueWithPath($0, nil, $1, $2) }
        var registerNamespace: (CGMutableImageMetadata, CFString, CFString) -> Bool = {
            CGImageMetadataRegisterNamespaceForPrefix($0, $1, $2, nil)
        }
        var setTag: (CGMutableImageMetadata, CFString, CGImageMetadataTag) -> Bool = { CGImageMetadataSetTagWithPath($0, nil, $1, $2) }
        var removePath: (CGMutableImageMetadata, CFString) -> Bool = { CGImageMetadataRemoveTagWithPath($0, nil, $1) }
        var serialize: (CGImageMetadata) -> Data? = { CGImageMetadataCreateXMPData($0, nil) as Data? }

        init() {}
    }

    /// The XMP object of an ImageIO output: rating and label, the catalog's descriptive values and
    /// every XMP-only value; nil when there is none of them (the path of every default-policy output).
    /// Throws when a value cannot be set.
    ///
    /// Also nil when the catalog's part only removes fields (an explicitly empty or too-long value)
    /// and nothing else is set: an empty object does not serialize (`CGImageMetadataCreateXMPData`
    /// returns nil, measured on macOS 27), and an output that carries no XMP value needs no XMP
    /// object. Before batch B1-J's defect fix such an export failed with "metadata could not be
    /// written: XMP packet". The removal itself is the field's absence from the IPTC dictionary.
    static func buildImageIOAdditions(_ metadata: OutputMetadata, operations: Operations = Operations()) throws -> CGMutableImageMetadata? {
        guard let extended = metadata.extended, !metadata.catalogFields.isEmpty || extended.xmpDescription != nil || extended.xmpOnly != nil else {
            return try buildRatingAndLabel(metadata, operations: operations)
        }
        let xmp = CGImageMetadataCreateMutable()
        let rated = try setRatingAndLabel(extended, in: xmp, operations)
        let described = try setCatalogValues(metadata, extended, in: xmp, operations)
        return rated || described ? xmp : nil
    }

    /// ``buildImageIOAdditions(_:operations:)`` for callers that only look (tests of the S06/S21a
    /// path); nil also when a value could not be set. The encoders use ``checkedImageIOAdditions(_:operations:)``.
    static func imageIOAdditions(_ metadata: OutputMetadata) -> CGImageMetadata? {
        try? buildImageIOAdditions(metadata)
    }

    /// Sets the values the output takes from the catalog and every XMP-only value. Returns whether
    /// anything was set; throws when ImageIO refuses one.
    @discardableResult
    static func setCatalogValues(_ metadata: OutputMetadata, _ extended: OutputExtendedMetadata, in xmp: CGMutableImageMetadata,
                                 _ operations: Operations = Operations()) throws -> Bool {
        var wrote = false
        let iptc = extended.iptc ?? OutputIPTC()
        func set(_ key: CFString, _ value: Any?, _ field: String) throws {
            guard let value else { return }
            guard operations.setProperty(xmp, kCGImagePropertyIPTCDictionary, key, value as CFTypeRef) else {
                throw OutputMetadata.metadataNotWritten(field)
            }
            wrote = true
        }
        // ImageIO maps TIFF Artist and the IPTC by-lines to the same `dc:creator`. Setting the by-line
        // list over the simple value a TIFF Artist left there (the JPEG XL packet sets the TIFF
        // duplicates first) empties `dc:creator` while reporting success (measured on macOS 27,
        // batch B1-J), so the list replaces whatever is there.
        func setCreators(_ names: [String], _ field: String) throws {
            guard !names.isEmpty else { return }
            _ = operations.removePath(xmp, "dc:creator" as CFString)
            try set(kCGImagePropertyIPTCByline, names, field)
        }
        // A value too long for IPTC-IIM (the catalog's or the original's) is in no property
        // dictionary: this XMP is its only carrier.
        try set(kCGImagePropertyIPTCCaptionAbstract, extended.xmpDescription, "Caption")
        if let only = extended.xmpOnly {
            try set(kCGImagePropertyIPTCObjectName, only.title, "Title")
            try setCreators(only.creators, "Creator")
            try set(kCGImagePropertyIPTCCopyrightNotice, only.copyrightNotice, "Copyright")
            try set(kCGImagePropertyIPTCSubLocation, only.sublocation, "Sublocation")
            try set(kCGImagePropertyIPTCCity, only.city, "City")
            try set(kCGImagePropertyIPTCProvinceState, only.provinceState, "State")
            try set(kCGImagePropertyIPTCCountryPrimaryLocationName, only.country, "Country")
            try set(kCGImagePropertyIPTCCountryPrimaryLocationCode, only.countryCode, "Country code")
            try set(kCGImagePropertyIPTCKeywords, only.keywords.isEmpty ? nil : only.keywords, OutputMetadata.catalogKeywordsName)
        }
        for name in metadata.catalogFields {
            switch name {
            case "Title": try set(kCGImagePropertyIPTCObjectName, iptc.title, name)
            case "Caption": try set(kCGImagePropertyIPTCCaptionAbstract, iptc.caption, name)
            case "Creator": try setCreators(iptc.creators, name)
            case "Copyright": try set(kCGImagePropertyIPTCCopyrightNotice, iptc.copyrightNotice, name)
            case "Sublocation": try set(kCGImagePropertyIPTCSubLocation, iptc.sublocation, name)
            case "City": try set(kCGImagePropertyIPTCCity, iptc.city, name)
            case "State": try set(kCGImagePropertyIPTCProvinceState, iptc.provinceState, name)
            case "Country": try set(kCGImagePropertyIPTCCountryPrimaryLocationName, iptc.country, name)
            case OutputMetadata.catalogKeywordsName:
                try set(kCGImagePropertyIPTCKeywords, iptc.keywords.isEmpty ? nil : iptc.keywords, name)
                if try setHierarchicalSubject(extended.hierarchicalKeywords, in: xmp, operations) { wrote = true }
            default: break
            }
        }
        return wrote
    }

    static let hierarchyFieldName = "Keyword hierarchy"

    /// `lr:hierarchicalSubject` as an unordered array ("Places|Japan|Kyoto"). False when there is no
    /// path; throws when the namespace cannot be registered or the array cannot be set.
    static func setHierarchicalSubject(_ paths: [String], in xmp: CGMutableImageMetadata, _ operations: Operations = Operations()) throws -> Bool {
        guard !paths.isEmpty else { return false }
        guard operations.registerNamespace(xmp, lightroomNamespace as CFString, lightroomPrefix as CFString),
              let tag = CGImageMetadataTagCreate(lightroomNamespace as CFString, lightroomPrefix as CFString, "hierarchicalSubject" as CFString,
                                                 .arrayUnordered, paths as CFArray),
              operations.setTag(xmp, "\(lightroomPrefix):hierarchicalSubject" as CFString, tag)
        else { throw OutputMetadata.metadataNotWritten(hierarchyFieldName) }
        return true
    }

    /// Rating and label only, or nil when there is neither.
    static func buildRatingAndLabel(_ metadata: OutputMetadata, operations: Operations = Operations()) throws -> CGMutableImageMetadata? {
        guard let extended = metadata.extended else { return nil }
        let hasRating = extended.rating.map { (1...5).contains($0) } ?? false
        let hasLabel = !(extended.label ?? "").isEmpty
        guard hasRating || hasLabel else { return nil }
        let xmp = CGImageMetadataCreateMutable()
        try setRatingAndLabel(extended, in: xmp, operations)
        return xmp
    }

    /// ``buildRatingAndLabel(_:operations:)`` for callers that only look; nil also when a value could not be set.
    static func ratingAndLabel(_ metadata: OutputMetadata) -> CGImageMetadata? {
        try? buildRatingAndLabel(metadata)
    }

    /// Sets the rating (1–5) and the label (non-empty); returns whether either was set.
    @discardableResult
    private static func setRatingAndLabel(_ extended: OutputExtendedMetadata, in xmp: CGMutableImageMetadata, _ operations: Operations) throws -> Bool {
        var wrote = false
        if let rating = extended.rating, (1...5).contains(rating) {
            guard operations.setPath(xmp, "xmp:Rating" as CFString, "\(rating)" as CFString) else { throw OutputMetadata.metadataNotWritten("Rating") }
            wrote = true
        }
        if let label = extended.label, !label.isEmpty {
            guard operations.setPath(xmp, "xmp:Label" as CFString, label as CFString) else { throw OutputMetadata.metadataNotWritten("Label") }
            wrote = true
        }
        return wrote
    }

    static let packetFieldName = "XMP packet"

    /// S21e: the XMP object of an ImageIO output for the encoders. Throws "metadata could not be
    /// written: <field>" when a value cannot be set or the object does not serialize, and "metadata
    /// too large to write" when it alone serializes to more than one packet may hold
    /// (``ExportDescriptiveLimits/maximumXMPPacketBytes``): the item then fails and no file is promoted.
    static func checkedImageIOAdditions(_ metadata: OutputMetadata, operations: Operations = Operations()) throws -> CGImageMetadata? {
        guard let xmp = try buildImageIOAdditions(metadata, operations: operations) else { return nil }
        guard let data = operations.serialize(xmp), !data.isEmpty else { throw OutputMetadata.metadataNotWritten(packetFieldName) }
        guard data.count <= ExportDescriptiveLimits.maximumXMPPacketBytes else { throw OutputMetadata.metadataTooLarge }
        return xmp
    }

    /// HEIC, AVIF and PNG (lease 12): ImageIO writes only the XMP object it is handed and these formats have no IPTC-IIM
    /// carrier, so an output whose XMP takes values from the catalog gets the whole packet, the original's own caption,
    /// by-line and location text included (as JPEG and TIFF since batch B1-J). Before, a HEIC under "All supported"
    /// lost the original's caption (S21e RU-2). Without catalog values it is ``checkedImageIOAdditions(_:operations:)``.
    static func checkedImageIOXMP(_ metadata: OutputMetadata, operations: Operations = Operations()) throws -> CGImageMetadata? {
        // Lease 12 (S21a RU-2 heic all-ratings): any XMP object replaces what ImageIO would derive from the IPTC dictionary,
        // so a rating or label alone (no catalog value) also takes the whole packet; before, a rated HEIC kept only
        // xmp:Rating and lost the original's title, caption, by-line and location.
        let rated = try buildRatingAndLabel(metadata, operations: operations) != nil
        guard carriesDescriptiveXMP(metadata) || rated else { return try checkedImageIOAdditions(metadata, operations: operations) }
        guard let xmp = try buildPacketMetadata(metadata, operations: operations) else { return nil }
        guard let data = operations.serialize(xmp), !data.isEmpty else { throw OutputMetadata.metadataNotWritten(packetFieldName) }
        guard data.count <= ExportDescriptiveLimits.maximumXMPPacketBytes else { throw OutputMetadata.metadataTooLarge }
        return xmp
    }

    /// S21e: the JPEG XL packet for the encoder, or nil when there is nothing to say. A packet over
    /// the bound, a refused value and a packet that does not serialize are typed failures of the
    /// item, never a file that silently lacks its `xml ` box or a value in it.
    static func checkedPacket(_ metadata: OutputMetadata, operations: Operations = Operations()) throws -> Data? {
        guard let data = try buildPacket(metadata, operations: operations) else { return nil }
        guard data.count <= ExportDescriptiveLimits.maximumXMPPacketBytes else { throw OutputMetadata.metadataTooLarge }
        return data
    }

    /// The full XMP packet for a JPEG XL `xml ` box, or nil when the policy leaves nothing to say
    /// beyond the required Exif fields (also nil when it is over the bound or a value could not be
    /// set: the encoder uses ``checkedPacket(_:operations:)``, which throws instead).
    static func packet(_ metadata: OutputMetadata) -> Data? {
        guard let data = try? buildPacket(metadata), data.count <= ExportDescriptiveLimits.maximumXMPPacketBytes else { return nil }
        return data
    }

    /// The serialized packet without the size bound; nil when nothing was set.
    static func serializedPacket(_ metadata: OutputMetadata) -> Data? {
        try? buildPacket(metadata)
    }

    /// Builds and serializes the JPEG XL packet; nil when no value was set.
    static func buildPacket(_ metadata: OutputMetadata, operations: Operations = Operations()) throws -> Data? {
        guard let xmp = try buildPacketMetadata(metadata, operations: operations) else { return nil }
        guard let data = operations.serialize(xmp), !data.isEmpty else { throw OutputMetadata.metadataNotWritten(packetFieldName) }
        return data
    }

    /// The XMP object of the whole packet (the JPEG XL `xml ` box, and since batch B1-J the XMP of
    /// a JPEG that takes values from the catalog); nil when no value was set.
    static func buildPacketMetadata(_ metadata: OutputMetadata, operations: Operations = Operations()) throws -> CGMutableImageMetadata? {
        let xmp = CGImageMetadataCreateMutable()
        var wrote = false
        // TIFF/Exif values: duplicates of the `Exif` box (a refusal leaves the output complete).
        func duplicate(_ dictionary: CFString, _ key: CFString, _ value: Any?) {
            guard let value else { return }
            if operations.setProperty(xmp, dictionary, key, value as CFTypeRef) { wrote = true }
        }
        // IPTC text: this packet is its only carrier in a JPEG XL file.
        func set(_ key: CFString, _ value: Any?, _ field: String) throws {
            guard let value else { return }
            guard operations.setProperty(xmp, kCGImagePropertyIPTCDictionary, key, value as CFTypeRef) else {
                throw OutputMetadata.metadataNotWritten(field)
            }
            wrote = true
        }
        duplicate(kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFMake, metadata.make)
        duplicate(kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFModel, metadata.model)
        duplicate(kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFArtist, metadata.artist)
        duplicate(kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFCopyright, metadata.copyright)
        duplicate(kCGImagePropertyExifDictionary, kCGImagePropertyExifDateTimeOriginal, metadata.dateTimeOriginal)
        if let extended = metadata.extended {
            if let iptc = extended.iptc {
                try set(kCGImagePropertyIPTCObjectName, iptc.title, "Title")
                try set(kCGImagePropertyIPTCCaptionAbstract, iptc.caption, "Caption")
                try set(kCGImagePropertyIPTCCity, iptc.city, "City")
                try set(kCGImagePropertyIPTCProvinceState, iptc.provinceState, "State")
                try set(kCGImagePropertyIPTCCountryPrimaryLocationName, iptc.country, "Country")
                try set(kCGImagePropertyIPTCCountryPrimaryLocationCode, iptc.countryCode, "Country code")
                try set(kCGImagePropertyIPTCSubLocation, iptc.sublocation, "Sublocation")
            }
            // Only a value actually set counts: a rating of 0 or an empty label leaves the object
            // empty, and an empty object does not serialize.
            if try setRatingAndLabel(extended, in: xmp, operations) { wrote = true }
            // S21e: the catalog's creator, copyright and keywords (the title, caption and location
            // above are already the effective ones), and every value carried as XMP only.
            if !metadata.catalogFields.isEmpty || extended.xmpDescription != nil || extended.xmpOnly != nil,
               try setCatalogValues(metadata, extended, in: xmp, operations) { wrote = true }
        }
        return wrote ? xmp : nil
    }

    // MARK: JPEG (batch B1-J)

    /// Whether an ImageIO output's XMP holds values from the catalog or values carried as XMP only
    /// (the S21e branch of ``buildImageIOAdditions(_:operations:)``).
    static func carriesDescriptiveXMP(_ metadata: OutputMetadata) -> Bool {
        guard let extended = metadata.extended else { return false }
        return !metadata.catalogFields.isEmpty || extended.xmpDescription != nil || extended.xmpOnly != nil
    }

    static let jpegStandardSignature = Data("http://ns.adobe.com/xap/1.0/".utf8) + [0]
    static let jpegExtendedSignature = Data("http://ns.adobe.com/xmp/extension/".utf8) + [0]
    /// The standard packet of a JPEG: one APP1 segment (65,533 payload bytes) less its signature,
    /// with the margin of the XMP specification (part 3, 1.1.3.1: 65,502 bytes).
    static let maximumJPEGStandardPacketBytes = 65_502
    /// One Extended XMP portion: an APP1 payload less the signature, GUID, full length and offset.
    static let maximumJPEGExtendedPortionBytes = 65_533 - 35 - 32 - 4 - 4
    /// What moves to Extended XMP when the packet does not fit one segment, largest first. Every
    /// other value is bounded at 1,024 bytes, so the rest always fits the standard packet.
    static let jpegExtendedCandidates = ["lr:hierarchicalSubject", "dc:subject", "dc:description"]
    static let xmpNoteNamespace = "http://ns.adobe.com/xmp/note/"

    /// S21e (batch B1-J): the XMP APP1 segments of a JPEG whose XMP holds values from the catalog or
    /// values carried as XMP only; nil for every other JPEG (ImageIO's own XMP: the S06/S21a path).
    ///
    /// Measured on macOS 27 (batch B1-J): ImageIO's JPEG writer derives IPTC-IIM datasets from the
    /// XMP object it is handed (`dc:title` → 2:05, `dc:creator` → 2:80, `photoshop:City` → 2:90,
    /// `dc:subject` → 2:25), whole and over their dataset bounds, so a value the export carries as
    /// XMP only got an IIM carrier anyway; and it writes a packet over one segment as Extended XMP
    /// whose GUID is not the MD5 of its data (some of its own outputs then read back without their
    /// keyword lists). Such a JPEG therefore gets no XMP from ImageIO (`kCGImageMetadataShouldExcludeXMP`;
    /// its IIM comes from the IPTC dictionary alone, which holds only values within their bounds),
    /// and this packet is inserted instead: the JPEG XL packet, built from the same filtered
    /// metadata, wrapped as a standard packet; when it does not fit one segment the largest lists
    /// move to Extended XMP (XMP specification part 3, 1.1.3.1: the GUID is the MD5 of the extended
    /// serialization and the standard packet names it in `xmpNote:HasExtendedXMP`). Throws
    /// "metadata could not be written: XMP packet" and "metadata too large to write" as the packet does.
    static func jpegSegments(_ metadata: OutputMetadata, operations: Operations = Operations()) throws -> [Data]? {
        guard carriesDescriptiveXMP(metadata), let full = try buildPacketMetadata(metadata, operations: operations) else { return nil }
        guard let whole = operations.serialize(full), !whole.isEmpty else { throw OutputMetadata.metadataNotWritten(packetFieldName) }
        guard whole.count <= ExportDescriptiveLimits.maximumXMPPacketBytes else { throw OutputMetadata.metadataTooLarge }
        if wrappedPacket(whole).count <= maximumJPEGStandardPacketBytes {
            return [app1(jpegStandardSignature + wrappedPacket(whole))]
        }
        guard let standard = CGImageMetadataCreateMutableCopy(full) else { throw OutputMetadata.metadataNotWritten(packetFieldName) }
        let moved = CGImageMetadataCreateMutable()
        guard operations.registerNamespace(moved, lightroomNamespace as CFString, lightroomPrefix as CFString) else {
            throw OutputMetadata.metadataNotWritten(hierarchyFieldName)
        }
        var remaining = whole
        for path in jpegExtendedCandidates where wrappedPacket(remaining).count > maximumJPEGStandardPacketBytes {
            guard let tag = CGImageMetadataCopyTagWithPath(full, nil, path as CFString) else { continue }
            guard operations.setTag(moved, path as CFString, tag), operations.removePath(standard, path as CFString),
                  let data = operations.serialize(standard), !data.isEmpty
            else { throw OutputMetadata.metadataNotWritten(packetFieldName) }
            remaining = data
        }
        guard let extendedData = operations.serialize(moved), !extendedData.isEmpty else {
            throw OutputMetadata.metadataNotWritten(packetFieldName)
        }
        let guid = PortableMD5.uppercaseHex(extendedData)
        guard operations.registerNamespace(standard, xmpNoteNamespace as CFString, "xmpNote" as CFString),
              operations.setPath(standard, "xmpNote:HasExtendedXMP" as CFString, guid as CFString),
              let standardData = operations.serialize(standard), !standardData.isEmpty
        else { throw OutputMetadata.metadataNotWritten(packetFieldName) }
        guard wrappedPacket(standardData).count <= maximumJPEGStandardPacketBytes else { throw OutputMetadata.metadataTooLarge }
        var segments = [app1(jpegStandardSignature + wrappedPacket(standardData))]
        var offset = 0
        while offset < extendedData.count {
            let portion = extendedData.subdata(in: offset..<min(extendedData.count, offset + maximumJPEGExtendedPortionBytes))
            var payload = jpegExtendedSignature + Data(guid.utf8)
            payload.append(bigEndian: UInt32(extendedData.count))
            payload.append(bigEndian: UInt32(offset))
            payload.append(portion)
            segments.append(app1(payload))
            offset += portion.count
        }
        return segments
    }

    // MARK: TIFF (batch B1-J)

    /// The tag 700 packet of a TIFF whose XMP holds values from the catalog or values carried as XMP
    /// only; nil for every other TIFF (ImageIO's own XMP: the S06/S21a path). The same packet as a
    /// JPEG's, in the `xpacket` wrapper, for the same reasons (``IPTCIIM``): ImageIO derives IIM
    /// datasets from the XMP object it gets, over their bounds, and writes no packet at all for an
    /// object that holds only a caption or a creator. Throws as ``checkedPacket(_:operations:)``.
    /// Nil also when nothing is left to set (the catalog only removes fields of a file that carries
    /// no other XMP value): the TIFF then takes the S06/S21a path, as the JPEG does.
    static func tiffPacket(_ metadata: OutputMetadata, operations: Operations = Operations()) throws -> Data? {
        guard carriesDescriptiveXMP(metadata), let packet = try checkedPacket(metadata, operations: operations) else { return nil }
        return wrappedPacket(packet)
    }

    /// A packet in the standard `xpacket` wrapper (as ImageIO's own JPEG XMP).
    static func wrappedPacket(_ packet: Data) -> Data {
        Data("<?xpacket begin=\"\u{FEFF}\" id=\"W5M0MpCehiHzreSzNTczkc9d\"?>\n".utf8) + packet + Data("<?xpacket end=\"w\"?>".utf8)
    }

    /// One APP1 marker segment around `payload` (at most 65,533 bytes).
    static func app1(_ payload: Data) -> Data {
        var segment = Data([0xFF, 0xE1])
        segment.append(bigEndian: UInt16(payload.count + 2))
        segment.append(payload)
        return segment
    }
}

private extension Data {
    mutating func append(bigEndian value: UInt32) {
        append(contentsOf: [UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)])
    }

    mutating func append(bigEndian value: UInt16) {
        append(contentsOf: [UInt8(value >> 8), UInt8(value & 0xFF)])
    }
}

/// The in-process reopen of an encoded output (S06 brief 4.1 step 4): a full decode through
/// ImageIO, then dimensions, depth, channels, alpha, color space, ICC (hashed), orientation and
/// the presence of location, serial numbers and maker notes. For HEIC and AVIF it also reads the
/// `meta` box with our bounded reader (stream depth, chroma, `colr`, `irot`/`imir`); for JPEG XL it
/// asks libjxl's header decoder (bit depth, orientation, color encoding). The independent Python
/// verifier repeats all of this with other decoders and its own parsers (V158–V166).
public struct ImageIOOutputInspector: ExportOutputInspector {
    public init() {}

    public func inspect(fileAt url: URL) throws -> OutputInspection {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options), let type = CGImageSourceGetType(source) as String? else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "the output cannot be reopened")
        }
        let count = CGImageSourceGetCount(source)
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any] ?? [:]
        let decodeOptions = [kCGImageSourceShouldCacheImmediately: true, kCGImageSourceShouldCache: true] as CFDictionary
        guard count >= 1, let image = CGImageSourceCreateImageAtIndex(source, 0, decodeOptions) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "the output does not decode")
        }
        // Force every pixel through the decoder (a truncated file fails here, not later).
        let decodedLength = image.dataProvider?.data.map { CFDataGetLength($0) } ?? 0
        let fully = decodedLength >= image.bytesPerRow * image.height
        let alpha = image.alphaInfo
        let hasAlpha = alpha == .first || alpha == .last || alpha == .premultipliedFirst || alpha == .premultipliedLast
        let space = image.colorSpace
        var iccHash: SHA256Digest?
        // Only an embedded profile counts (ImageIO names it in the properties); a decoder default
        // color space is not an embedded ICC.
        if properties[kCGImagePropertyProfileName] != nil, let icc = space?.copyICCData() as Data? {
            iccHash = try? SHA256Digest(bytes: ParserSHA256.digest([UInt8](icc)))
        }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue
        let hasGPS = properties[kCGImagePropertyGPSDictionary] != nil
        let hasMakerNote = properties.keys.contains { ($0 as String).hasPrefix("{MakerNote") || ($0 as String).hasPrefix("{Maker") }
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let aux = properties[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] ?? [:]
        let hasSerial = exif[kCGImagePropertyExifBodySerialNumber] != nil || exif[kCGImagePropertyExifLensSerialNumber] != nil
            || aux[kCGImagePropertyExifAuxSerialNumber] != nil || aux[kCGImagePropertyExifAuxLensSerialNumber] != nil
        let container = Self.containerFacts(of: url, typeIdentifier: type)
        return OutputInspection(
            typeIdentifier: type, width: image.width, height: image.height, bitsPerComponent: image.bitsPerComponent,
            componentCount: space?.numberOfComponents ?? 0, hasAlpha: hasAlpha, colorSpaceName: space?.name as String?,
            iccSHA256: iccHash, orientation: orientation, hasGPS: hasGPS, hasMakerNote: hasMakerNote, imageCount: count, fullyDecoded: fully,
            streamBitDepth: container?.bitDepth, streamChroma: container?.chroma, containerColor: container?.color,
            containerHasICC: container?.hasICC, containerColorSpecified: container?.colorSpecified, containerRotation: container?.rotation,
            hasSerialNumber: hasSerial
        )
    }

    /// What the container itself declares.
    struct ContainerFacts: Hashable {
        var bitDepth: Int?
        var chroma: String?
        var color: String?
        var hasICC: Bool
        var colorSpecified: Bool
        var rotation: Int
    }

    /// HEIC/AVIF: the bounded `meta` reader on the first 8 MiB; JPEG XL: libjxl's header decoder on
    /// the first 1 MiB. Nil for the other formats, or when the container cannot be read (the
    /// structural check then fails with "stream depth could not be read").
    static func containerFacts(of url: URL, typeIdentifier: String) -> ContainerFacts? {
        let isHEIF = typeIdentifier == ExportFormat.heic.typeIdentifier || typeIdentifier == ExportFormat.avif.typeIdentifier
        let isJXL = typeIdentifier == ExportFormat.jxl.typeIdentifier
        guard isHEIF || isJXL, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let length = try? handle.seekToEnd(), (try? handle.seek(toOffset: 0)) != nil else { return nil }
        let limit = isHEIF ? ISOBMFFImageReader.maximumPrefixBytes : 1 << 20
        guard let prefix = try? handle.read(upToCount: Int(min(UInt64(limit), length))), !prefix.isEmpty else { return nil }
        if isJXL { return LibJXLHeaderReader.containerFacts(prefix) }
        return heifFacts([UInt8](prefix), fileLength: Int(length))
    }

    /// Pure mapping of the `meta` facts (tested with synthetic boxes).
    static func heifFacts(_ prefix: [UInt8], fileLength: Int) -> ContainerFacts? {
        let facts: ISOBMFFImageFacts
        do {
            facts = try ISOBMFFImageReader.facts(prefix: prefix, fileLength: fileLength)
        } catch {
            return nil
        }
        let specifiedNCLX = facts.nclx.first { $0.primaries != 2 && $0.transfer != 2 }
        var color: String?
        if facts.iccProfileCount > 0 {
            color = "icc"
        } else if let triple = facts.nclx.first {
            color = "nclx \(triple.primaries)/\(triple.transfer)/\(triple.matrix)"
        }
        return ContainerFacts(
            bitDepth: facts.streamBitDepth, chroma: facts.chroma, color: color, hasICC: facts.iccProfileCount > 0,
            colorSpecified: facts.iccProfileCount > 0 || specifiedNCLX != nil, rotation: facts.rotationOrMirror
        )
    }
}
