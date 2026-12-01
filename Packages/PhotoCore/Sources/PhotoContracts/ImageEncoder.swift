import Foundation
import PhotoDomain

/// A packed, top-down, upright RGB raster ready for an encoder: 3 samples per pixel, no alpha,
/// 8 or 16 bits per sample (16-bit samples in the host's little-endian order), encoded as
/// `colorEncoding` says (S06: sRGB IEC61966-2.1; S21a: any offered output space, with the
/// transfer curve named, C21-12), quantized round-half-to-even by our own kernel (S06 brief 3.2
/// step 4). A 10-bit output is a 16-bit raster that ImageIO reduces.
///
/// `@unchecked Sendable`: the bytes are written once (by the quantize command buffers, which
/// have completed before the raster is handed out, or by a test) and only read afterwards. The
/// memory stays valid while the raster lives (`owner` keeps a Metal buffer alive, or
/// `deallocate` frees CPU memory).
public final class OutputRaster: @unchecked Sendable {
    public let width: Int
    public let height: Int
    public let bitsPerSample: Int
    public let rowBytes: Int
    public let bytes: UnsafeMutableRawBufferPointer
    /// How the samples are encoded. An encoder refuses a raster whose encoding differs from the
    /// one its settings ask for, so pixels can never be tagged with another space.
    public let colorEncoding: OutputColorEncoding
    private let owner: AnyObject?
    private let deallocate: (@Sendable () -> Void)?

    public static let channels = 3

    public init(width: Int, height: Int, bitsPerSample: Int, rowBytes: Int, bytes: UnsafeMutableRawBufferPointer, owner: AnyObject?,
                deallocate: (@Sendable () -> Void)? = nil, colorEncoding: OutputColorEncoding = .srgb) {
        self.width = width
        self.height = height
        self.bitsPerSample = bitsPerSample
        self.rowBytes = rowBytes
        self.bytes = bytes
        self.owner = owner
        self.deallocate = deallocate
        self.colorEncoding = colorEncoding
    }

    /// A zero-filled CPU raster (tests and the CPU reference).
    public static func allocate(width: Int, height: Int, bitsPerSample: Int,
                                colorEncoding: OutputColorEncoding = .srgb) throws(PhotoError) -> OutputRaster {
        guard width > 0, height > 0, bitsPerSample == 8 || bitsPerSample == 16 else {
            throw PhotoError(.invalidInput, safeDiagnostic: "raster \(width)x\(height) at \(bitsPerSample) bits is not valid")
        }
        let rowBytes = width * channels * (bitsPerSample / 8)
        let memory = UnsafeMutableRawBufferPointer.allocate(byteCount: rowBytes * height, alignment: 16)
        memory.initializeMemory(as: UInt8.self, repeating: 0)
        let address = UInt(bitPattern: memory.baseAddress)
        return OutputRaster(width: width, height: height, bitsPerSample: bitsPerSample, rowBytes: rowBytes, bytes: memory, owner: nil,
                            deallocate: {
                                UnsafeMutableRawBufferPointer(start: UnsafeMutableRawPointer(bitPattern: address), count: rowBytes * height).deallocate()
                            }, colorEncoding: colorEncoding)
    }

    deinit { deallocate?() }

    public var byteCount: Int { rowBytes * height }

    /// Sample `channel` (0 R, 1 G, 2 B) at (x, y) as an integer code value.
    public func sample(x: Int, y: Int, channel: Int) -> Int {
        let offset = y * rowBytes + x * Self.channels * (bitsPerSample / 8) + channel * (bitsPerSample / 8)
        if bitsPerSample == 8 { return Int(bytes[offset]) }
        return Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
    }
}

/// A capture location (All supported metadata only, and only when "Exclude location" is off;
/// ADR-052 item 2).
public struct OutputLocation: Sendable, Hashable {
    /// Signed degrees, north positive.
    public var latitude: Double
    /// Signed degrees, east positive.
    public var longitude: Double
    /// Meters above sea level (negative: below).
    public var altitude: Double?
    /// "yyyy:MM:dd" (UTC), as the source records it.
    public var dateStamp: String?
    /// "HH:mm:ss" (UTC).
    public var timeStamp: String?
    /// Degrees, 0 ≤ d < 360.
    public var imageDirection: Double?
    /// "T" (true north) or "M" (magnetic).
    public var imageDirectionReference: String?

    public init(latitude: Double, longitude: Double, altitude: Double? = nil, dateStamp: String? = nil, timeStamp: String? = nil,
                imageDirection: Double? = nil, imageDirectionReference: String? = nil) {
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.dateStamp = dateStamp
        self.timeStamp = timeStamp
        self.imageDirection = imageDirection
        self.imageDirectionReference = imageDirectionReference
    }
}

/// IPTC text an output carries (All supported metadata only): the original file's, with the
/// catalog's value in place of each field the photo's frozen revision sets (S21e). The location
/// text is removed by "Exclude location" together with GPS (ADR-052 item 2).
public struct OutputIPTC: Sendable, Hashable {
    public var title: String?
    public var caption: String?
    public var creators: [String]
    public var city: String?
    public var provinceState: String?
    public var country: String?
    public var countryCode: String?
    public var sublocation: String?
    /// S21e: the catalog's copyright (IPTC CopyrightNotice, `dc:rights`). Nil when the catalog sets
    /// none: the original's copyright then travels in ``OutputMetadata/copyright`` only, as before.
    public var copyrightNotice: String?
    /// S21e: the catalog keywords as a flat list (IPTC Keywords, `dc:subject`); empty without the
    /// Keywords choice.
    public var keywords: [String]

    public init(title: String? = nil, caption: String? = nil, creators: [String] = [], city: String? = nil, provinceState: String? = nil,
                country: String? = nil, countryCode: String? = nil, sublocation: String? = nil, copyrightNotice: String? = nil,
                keywords: [String] = []) {
        self.title = title
        self.caption = caption
        self.creators = creators
        self.city = city
        self.provinceState = provinceState
        self.country = country
        self.countryCode = countryCode
        self.sublocation = sublocation
        self.copyrightNotice = copyrightNotice
        self.keywords = keywords
    }

    public var hasLocationText: Bool { city != nil || provinceState != nil || country != nil || countryCode != nil || sublocation != nil }
    public var isEmpty: Bool {
        title == nil && caption == nil && creators.isEmpty && !hasLocationText && copyrightNotice == nil && keywords.isEmpty
    }

    /// The same text without city, state/province, country and sublocation.
    public func removingLocation() -> OutputIPTC {
        OutputIPTC(title: title, caption: caption, creators: creators, copyrightNotice: copyrightNotice, keywords: keywords)
    }
}

/// What only "All supported metadata" may carry (S21 brief 5.5; ADR-052 item 2): the extended
/// capture fields, body and lens serial numbers, the capture location, the original's IPTC text,
/// and the catalog rating and label. It is nil under the other policies, so their outputs cannot
/// carry any of it.
public struct OutputExtendedMetadata: Sendable, Hashable {
    public var bodySerialNumber: String?
    public var lensSerialNumber: String?
    public var location: OutputLocation?
    public var iptc: OutputIPTC?
    public var exposureProgram: Int?
    public var meteringMode: Int?
    public var flash: Int?
    public var whiteBalance: Int?
    public var exposureBias: Double?
    /// Minimum and maximum focal length, minimum f-number at each (Exif LensSpecification).
    public var lensSpecification: [Double]?
    /// 1…5 stars (0 is not written).
    public var rating: Int?
    /// The color label's name ("Red", …).
    public var label: String?
    /// S21e: the catalog keywords as hierarchy paths ("Places|Japan|Kyoto", `lr:hierarchicalSubject`);
    /// empty without the Keywords choice.
    public var hierarchicalKeywords: [String] = []
    /// S21e: a caption that is too long for IPTC-IIM's caption dataset (over 2,000 bytes; at most the
    /// catalog's 2,000 characters): written as XMP `dc:description` only, never shortened. When it is
    /// set, ``OutputIPTC/caption`` is nil.
    public var xmpDescription: String?
    /// S21e: IPTC text that is too long for its IPTC-IIM dataset (title 64 bytes, by-line 32,
    /// copyright notice 128, city, sublocation and province/state 32, country 64, a keyword 64;
    /// ``ExportDescriptiveLimits``): written whole in XMP only, never handed to the IPTC property
    /// dictionary and never shortened. A value set here is nil (a list: empty) in ``iptc``. The by-lines
    /// and the keywords move as whole lists. The caption's counterpart is ``xmpDescription``; an
    /// original's country code over three bytes moves too (batch B1-J). Since batch B1-J (ADR-096
    /// item 3) a JPEG's or TIFF's IIM carries the longest prefix of such a keyword list that fits
    /// (`IPTCIIM` in PhotoImaging) and the item's note says so.
    public var xmpOnly: OutputIPTC?

    public init() {}

    /// The flat keyword list the output carries, whichever carrier holds it.
    public var writtenKeywords: [String] {
        let direct = iptc?.keywords ?? []
        return direct.isEmpty ? (xmpOnly?.keywords ?? []) : direct
    }

    public var presentFieldNames: [String] {
        var names: [String] = []
        if bodySerialNumber != nil { names.append("BodySerialNumber") }
        if lensSerialNumber != nil { names.append("LensSerialNumber") }
        if location != nil { names.append("GPS") }
        if let iptc {
            if iptc.title != nil { names.append("IPTC:Title") }
            if iptc.caption != nil { names.append("IPTC:Caption") }
            if !iptc.creators.isEmpty { names.append("IPTC:Creator") }
            if iptc.hasLocationText { names.append("IPTC:Location") }
            if iptc.copyrightNotice != nil { names.append("IPTC:CopyrightNotice") }
            if !iptc.keywords.isEmpty { names.append("IPTC:Keywords") }
        }
        if !hierarchicalKeywords.isEmpty { names.append("XMP:HierarchicalSubject") }
        if xmpDescription != nil { names.append("XMP:Description") }
        if let xmpOnly {
            if xmpOnly.title != nil { names.append("XMP:Title") }
            if !xmpOnly.creators.isEmpty { names.append("XMP:Creator") }
            if xmpOnly.hasLocationText { names.append("XMP:Location") }
            if xmpOnly.copyrightNotice != nil { names.append("XMP:Rights") }
            if !xmpOnly.keywords.isEmpty { names.append("XMP:Subject") }
        }
        if exposureProgram != nil { names.append("ExposureProgram") }
        if meteringMode != nil { names.append("MeteringMode") }
        if flash != nil { names.append("Flash") }
        if whiteBalance != nil { names.append("WhiteBalance") }
        if exposureBias != nil { names.append("ExposureBiasValue") }
        if lensSpecification != nil { names.append("LensSpecification") }
        if rating != nil { names.append("XMP:Rating") }
        if label != nil { names.append("XMP:Label") }
        return names
    }
}

/// The person choice of one output (S21e): whether person keywords were left out, and how many.
public struct OutputPersonInfo: Sendable, Hashable {
    public let removed: Bool
    public let keywordsLeftOut: Int

    public init(removed: Bool, keywordsLeftOut: Int) {
        self.removed = removed
        self.keywordsLeftOut = removed ? keywordsLeftOut : 0
    }
}

/// The keyword lists of one output before the size bounds (S21e).
public struct OutputCatalogKeywords: Sendable, Hashable {
    public let flat: [String]
    public let hierarchy: [String]

    public init(flat: [String], hierarchy: [String]) {
        self.flat = flat
        self.hierarchy = hierarchy
    }
}

/// Metadata an output may carry, already filtered by the policy (S06 brief 3.5; ADR-045 item 2,
/// ADR-052 item 2). MakerNotes, embedded thumbnails/previews and RAW offsets are never members.
/// GPS, the IPTC location text and body or lens serial numbers exist only inside `extended`,
/// which is nil unless the user chose "All supported metadata".
public struct OutputMetadata: Sendable, Hashable {
    public var software: String
    public var make: String?
    public var model: String?
    public var artist: String?
    public var copyright: String?
    /// EXIF `DateTimeOriginal` text ("yyyy:MM:dd HH:mm:ss"), as the source records it.
    public var dateTimeOriginal: String?
    public var subsecTimeOriginal: String?
    public var exposureTime: Double?
    public var fNumber: Double?
    public var focalLength: Double?
    public var focalLengthIn35mmFilm: Int?
    public var lensMake: String?
    public var lensModel: String?
    public var iso: Int?
    /// Allowlisted fields the source does not provide or ImageIO cannot read (listed in the
    /// Metadata section, never dropped silently; docs/32:61), e.g. "ISO".
    public var unavailable: [String]
    /// All supported metadata only.
    public var extended: OutputExtendedMetadata?
    /// S21e: what this output takes from the catalog, by canonical name ("Creator", "Copyright",
    /// "Title", "Caption", "Sublocation", "City", "State", "Country", "Keywords"), in panel order.
    /// A field the catalog sets to explicitly empty is listed too (the output then carries no value
    /// for it). Empty: the catalog contributes nothing, and the output is what it was before S21e.
    public var catalogFields: [String]
    /// S21e: catalog values the policy admits but that were not written, with the reason
    /// ("Copyright (longer than 1,024 bytes)", "keywords: over the export size bound").
    public var catalogNotWritten: [String]
    /// S21e: catalog values written in an unusual way: "<field>: XMP only, too long for IIM" for each
    /// catalog value longer than its IPTC-IIM dataset bound, "keywords: XMP only, too long for IIM".
    public var catalogNotes: [String]
    /// S21e: the photo's keyword lists as the export flags give them, whole, when the policy writes
    /// keywords (nil otherwise). The lists actually written are in `extended`; a list over its
    /// bound is written nowhere and is described here, for the item's record (counts and hash).
    public var catalogKeywords: OutputCatalogKeywords?
    /// S21e: "Remove person info" as applied to this output, and how many person keywords it left
    /// out; nil when the settings write no keywords for this photo.
    public var catalogPersonInfo: OutputPersonInfo?

    public init(software: String) {
        self.software = software
        unavailable = []
        catalogFields = []
        catalogNotWritten = []
        catalogNotes = []
    }

    /// Only the required fields (policy "None except required"): the encoder still writes
    /// orientation 1, the true dimensions, the color tag and Software.
    public static func requiredOnly(software: String) -> OutputMetadata { OutputMetadata(software: software) }

    /// The allowlisted fields present, by canonical name (verifier V65/V163 compares the written
    /// keys with exactly this set).
    public var presentFieldNames: [String] {
        var names = ["Software"]
        if make != nil { names.append("Make") }
        if model != nil { names.append("Model") }
        if artist != nil { names.append("Artist") }
        if copyright != nil { names.append("Copyright") }
        if dateTimeOriginal != nil { names.append("DateTimeOriginal") }
        if subsecTimeOriginal != nil { names.append("SubsecTimeOriginal") }
        if exposureTime != nil { names.append("ExposureTime") }
        if fNumber != nil { names.append("FNumber") }
        if focalLength != nil { names.append("FocalLength") }
        if focalLengthIn35mmFilm != nil { names.append("FocalLenIn35mmFilm") }
        if lensMake != nil { names.append("LensMake") }
        if lensModel != nil { names.append("LensModel") }
        if iso != nil { names.append("ISOSpeedRatings") }
        return names + (extended?.presentFieldNames ?? [])
    }
}

/// Where an encoder writes. A sequential byte consumer is the default (S06 brief 4.1 step 3);
/// encoders whose ImageIO writer cannot stream (or when M2 fails) write an owned temporary URL
/// that the caller created exclusively first and deletes on any failure (ADR-038: a failed
/// Finalize can leave a 0-byte file).
public enum EncoderSink: Sendable {
    case consumer(any OutputByteSink)
    case temporaryURL(URL)
}

/// A sequential sink of encoded bytes. `write` returns false after the first failure; the sink
/// keeps that first error (a real `ENOSPC`/`EDQUOT` maps to `diskFull`).
public protocol OutputByteSink: AnyObject, Sendable {
    func write(_ bytes: UnsafeRawBufferPointer) -> Bool
    var firstError: PhotoError? { get }
    var bytesWritten: Int64 { get }
}

/// How an encoder declares color (S21: AVIF uses CICP or "unspecified = sRGB", ADR-038).
public enum EncoderColorEncoding: String, Sendable, Hashable, Codable {
    case icc
    case cicp
    case unspecifiedMeansSRGB
    /// JPEG XL's enumerated primaries and transfer function.
    case enumerated
}

public enum EncoderSinkKind: String, Sendable, Hashable, Codable {
    case dataConsumer
    case temporaryURL
}

/// What an encoder can do (S06 brief section 8; shaped for S21's PNG/HEIC/AVIF/JPEG XL).
public struct EncoderCapabilities: Sendable, Hashable {
    public let bitDepths: Set<Int>
    public let colorEncodings: Set<EncoderColorEncoding>
    public let colorProfiles: Set<String>
    public let alpha: Bool
    public let lossless: Bool
    public let lossy: Bool
    public let metadataContainers: Set<String>
    /// AVIF needs upright pixels: ImageIO writes no rotation box (ADR-038).
    public let writesOrientationBox: Bool
    /// Effort cap at full resolution on 8 GB (JPEG XL ≤ 7, ADR-038); nil when not applicable.
    public let maximumEffortAtFullResolution: Int?
    public let sinks: Set<EncoderSinkKind>
    public let metadataPolicies: Set<ExportMetadataPolicy>
    /// The output spaces this encoder can tag (the per-depth table is ``ExportFormat/colorSpaces(bitDepth:)``).
    public let colorSpaces: Set<ExportColorSpace>

    public init(
        bitDepths: Set<Int>, colorEncodings: Set<EncoderColorEncoding>, colorProfiles: Set<String>, alpha: Bool, lossless: Bool,
        lossy: Bool, metadataContainers: Set<String>, writesOrientationBox: Bool, maximumEffortAtFullResolution: Int?,
        sinks: Set<EncoderSinkKind>, metadataPolicies: Set<ExportMetadataPolicy>, colorSpaces: Set<ExportColorSpace> = [.srgb]
    ) {
        self.colorSpaces = colorSpaces
        self.bitDepths = bitDepths
        self.colorEncodings = colorEncodings
        self.colorProfiles = colorProfiles
        self.alpha = alpha
        self.lossless = lossless
        self.lossy = lossy
        self.metadataContainers = metadataContainers
        self.writesOrientationBox = writesOrientationBox
        self.maximumEffortAtFullResolution = maximumEffortAtFullResolution
        self.sinks = sinks
        self.metadataPolicies = metadataPolicies
    }
}

/// What an encode produced.
public struct EncodedFacts: Sendable, Hashable {
    public let encoderIdentity: String
    /// "4:2:0", "4:4:4", … when the format has chroma subsampling and it is known; else nil.
    public let chromaSubsampling: String?
    public let milliseconds: Int
    /// The metadata fields written (the policy's allowlist intersected with what the source had).
    public let writtenFields: [String]
    /// How the color is declared in the file: "icc", "unspecified = sRGB (no ICC)", "jxl-enum p3/srgb", …
    public let colorTag: String?
    /// SHA-256 (hex) of the ICC profile handed to the encoder, when the tag is an ICC profile.
    public let embeddedICCSHA256: String?
    /// JPEG XL: the effort actually used (≤ 7) and the worker threads.
    public let effort: Int?
    public let workerThreads: Int?
    /// Batch B1-J (ADR-096 item 3): what the file's IPTC-IIM left out, as the item's one line
    /// ("IPTC keywords limited to 75; full list in XMP"; ``ExportIPTCNote``); nil when nothing was
    /// left out, and for a format without IPTC-IIM.
    public let iptcNote: String?

    public init(encoderIdentity: String, chromaSubsampling: String?, milliseconds: Int, writtenFields: [String], colorTag: String? = nil,
                embeddedICCSHA256: String? = nil, effort: Int? = nil, workerThreads: Int? = nil, iptcNote: String? = nil) {
        self.iptcNote = iptcNote
        self.encoderIdentity = encoderIdentity
        self.chromaSubsampling = chromaSubsampling
        self.milliseconds = milliseconds
        self.writtenFields = writtenFields
        self.colorTag = colorTag
        self.embeddedICCSHA256 = embeddedICCSHA256
        self.effort = effort
        self.workerThreads = workerThreads
    }
}

/// One output format's encoder (S06 brief section 8). Encoders are registered by `formatID`, so
/// S21 adds PNG, HEIC, AVIF and JPEG XL without touching job code. `encode` is a blocking native
/// call: it runs under the item's heavy lease and is noninterruptible (`isCancelled` is checked
/// only before it starts).
public protocol ImageEncoder: Sendable {
    var formatID: String { get }
    /// The encoder identity recorded in provenance (ImageIO: the OS build; libjxl: its version).
    var identity: String { get }
    var capabilities: EncoderCapabilities { get }
    /// Throws `unsupportedOperation` for another format's settings or a field a later slice owns,
    /// and `invalidInput` (naming the field) for an invalid combination such as JPEG XL effort 9 or
    /// lossless AVIF (never a silent substitution; S21 brief 2.1, T21-2).
    func validate(_ settings: ExportSettings) throws(PhotoError)
    /// Output size and the encoder's own resident memory for a `width`×`height` image.
    func estimate(width: Int, height: Int, settings: ExportSettings) -> (outputBytes: Int64, residentBytes: Int)
    func encode(
        _ raster: OutputRaster, metadata: OutputMetadata, settings: ExportSettings, sink: EncoderSink,
        isCancelled: @Sendable () -> Bool
    ) throws -> EncodedFacts
}

/// The encoders of this build by format.
public protocol ImageEncoderRegistry: Sendable {
    /// The formats that can be encoded now, in menu order.
    var formats: [ExportFormat] { get }
    func encoder(for format: ExportFormat) throws(PhotoError) -> any ImageEncoder
    /// Why `format` cannot be encoded in this build, in words for the panel ("The JPEG XL encoder
    /// is not installed in this build."), or nil when it can. A format without an encoder is shown
    /// disabled with this reason; it is never silently missing (S21a).
    func unavailableReason(for format: ExportFormat) -> String?
}

extension ImageEncoderRegistry {
    public func unavailableReason(for format: ExportFormat) -> String? {
        formats.contains(format) ? nil : "The \(format.title) encoder is not installed in this build."
    }
}

/// Reads the allowlisted metadata of an original (through ImageIO in PhotoImaging).
public protocol OutputMetadataReader: Sendable {
    func read(sourceAt url: URL, policy: ExportMetadataPolicy, software: String) -> OutputMetadata
    /// The same with the full metadata choice: under All supported the extended fields are filled,
    /// and "Exclude location" removes GPS and the IPTC location text (ADR-052 item 2).
    func read(sourceAt url: URL, settings: ExportMetadataSettings, software: String) -> OutputMetadata
}

extension OutputMetadataReader {
    public func read(sourceAt url: URL, settings: ExportMetadataSettings, software: String) -> OutputMetadata {
        read(sourceAt: url, policy: settings.policy, software: software)
    }
}

/// What an independent in-process reopen of an encoded file shows (S06 brief 4.1 step 4; S21a adds
/// the container facts of HEIC, AVIF and JPEG XL, read by our own bounded box reader or by
/// libjxl's header decoder, because ImageIO's decoded depth and color space do not show them).
public struct OutputInspection: Sendable, Hashable {
    public let typeIdentifier: String
    public let width: Int
    public let height: Int
    public let bitsPerComponent: Int
    public let componentCount: Int
    public let hasAlpha: Bool
    /// The decoded image's color space name (`kCGColorSpaceSRGB` for an sRGB output).
    public let colorSpaceName: String?
    /// SHA-256 of the embedded ICC profile data, when there is one.
    public let iccSHA256: SHA256Digest?
    /// The orientation tag, nil when absent.
    public let orientation: Int?
    public let hasGPS: Bool
    public let hasMakerNote: Bool
    public let imageCount: Int
    /// Every pixel decoded (a full decode, not just the header).
    public let fullyDecoded: Bool
    /// Bits per sample of the coded stream (`pixi` / `av1C` / `hvcC`, or the JPEG XL header); nil
    /// when the container was not read (JPEG, TIFF, PNG: `bitsPerComponent` is the stream's).
    public let streamBitDepth: Int?
    /// "4:2:0" … from `av1C` / `hvcC`, when read.
    public let streamChroma: String?
    /// The container's own color declaration, when read: "icc", "nclx 2/2/6", "jxl-enum p3/srgb", "jxl-icc".
    public let containerColor: String?
    /// The container carries an ICC profile (`colr prof`/`rICC`, or JPEG XL "ICC follows"); nil when not read.
    public let containerHasICC: Bool?
    /// The container states its color: an ICC profile, an `nclx` whose primaries and transfer are not
    /// "unspecified" (2), or a JPEG XL color encoding; nil when not read.
    public let containerColorSpecified: Bool?
    /// A rotation or mirror the container asks a reader to apply (`irot`/`imir`, JPEG XL orientation ≠ 1), in
    /// quarter turns or 1 for a mirror; 0 when upright; nil when not read.
    public let containerRotation: Int?
    public let hasSerialNumber: Bool

    public init(
        typeIdentifier: String, width: Int, height: Int, bitsPerComponent: Int, componentCount: Int, hasAlpha: Bool,
        colorSpaceName: String?, iccSHA256: SHA256Digest?, orientation: Int?, hasGPS: Bool, hasMakerNote: Bool, imageCount: Int,
        fullyDecoded: Bool, streamBitDepth: Int? = nil, streamChroma: String? = nil, containerColor: String? = nil,
        containerHasICC: Bool? = nil, containerColorSpecified: Bool? = nil, containerRotation: Int? = nil, hasSerialNumber: Bool = false
    ) {
        self.typeIdentifier = typeIdentifier
        self.width = width
        self.height = height
        self.bitsPerComponent = bitsPerComponent
        self.componentCount = componentCount
        self.hasAlpha = hasAlpha
        self.colorSpaceName = colorSpaceName
        self.iccSHA256 = iccSHA256
        self.orientation = orientation
        self.hasGPS = hasGPS
        self.hasMakerNote = hasMakerNote
        self.imageCount = imageCount
        self.fullyDecoded = fullyDecoded
        self.streamBitDepth = streamBitDepth
        self.streamChroma = streamChroma
        self.containerColor = containerColor
        self.containerHasICC = containerHasICC
        self.containerColorSpecified = containerColorSpecified
        self.containerRotation = containerRotation
        self.hasSerialNumber = hasSerialNumber
    }

    /// The depth the coded stream has: the container's when it was read, else ImageIO's.
    public var effectiveBitDepth: Int { streamBitDepth ?? bitsPerComponent }

    /// The structural checks of S06 brief 4.1 step 4 for an output of `settings` at the expected
    /// size; nil when they pass, else the failed check (for `integrityFailure`). S21a adds: the
    /// type; the stream depth (HEIC, AVIF and JPEG XL need the container facts: a "10-bit" file
    /// whose stream is 8-bit fails here); a color declaration (an ICC profile for JPEG, TIFF and
    /// PNG; an ICC profile or a specified `nclx` for HEIC and AVIF, except sRGB AVIF and sRGB HEIC, which
    /// ImageIO leaves "unspecified = sRGB", ADR-038 / ADR-089; a readable color encoding for JPEG XL); no rotation or
    /// mirror box; and location and serial numbers only when the metadata choice includes them.
    /// The exact tag is asserted by the independent verifier (V160), not here.
    public func failedCheck(expectedWidth: Int, expectedHeight: Int, settings: ExportSettings) -> String? {
        if !fullyDecoded { return "the output did not decode fully" }
        if imageCount != 1 { return "the output holds \(imageCount) images" }
        if typeIdentifier != settings.format.typeIdentifier {
            return "the output is \(typeIdentifier), expected \(settings.format.typeIdentifier)"
        }
        if width != expectedWidth || height != expectedHeight {
            return "the output is \(width)x\(height), expected \(expectedWidth)x\(expectedHeight)"
        }
        let needsContainerFacts = settings.format == .heic || settings.format == .avif || settings.format == .jxl
        if needsContainerFacts, streamBitDepth == nil { return "the output's stream depth could not be read" }
        if effectiveBitDepth != settings.bitDepth {
            return "the output has \(effectiveBitDepth) bits per sample, expected \(settings.bitDepth)"
        }
        if hasAlpha || componentCount != 3 { return "the output is not 3-channel RGB without alpha" }
        if needsContainerFacts {
            let unspecifiedIsAccepted = settings.format.writesSRGBAsUnspecified && settings.colorSpace == .srgb
            if !unspecifiedIsAccepted, containerColorSpecified != true { return "the output does not declare its color space" }
        } else if iccSHA256 == nil {
            return "the output has no ICC profile"
        }
        if let orientation, orientation != 1 { return "the output orientation is \(orientation), expected 1" }
        if let containerRotation, containerRotation != 0 { return "the output carries a rotation or mirror box" }
        if hasMakerNote { return "the output carries maker notes" }
        if hasGPS, !settings.metadata.includesLocation { return "the output carries location" }
        if hasSerialNumber, !settings.metadata.includesSerialNumbers { return "the output carries a serial number" }
        return nil
    }
}

/// Reopens an encoded output and decodes it fully (PhotoImaging; S06 brief 4.1 step 4).
public protocol ExportOutputInspector: Sendable {
    func inspect(fileAt url: URL) throws -> OutputInspection
}
