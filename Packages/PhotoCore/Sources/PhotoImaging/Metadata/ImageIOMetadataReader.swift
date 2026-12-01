import Foundation
import ImageIO
import PhotoContracts
import PhotoDomain
import PhotoParsers
import UniformTypeIdentifiers

/// Import metadata through ImageIO (S03 brief section 4): `kCGImageSourceShouldCache` is
/// false on every call and only properties are read, never pixels. The RAW provider's
/// native size is asked only for a RAW ImageIO declares no size for (below; S04 owns the RAW provider). Call it on the
/// import worker, one file at a time, never on the main actor.
///
/// B1-E follow-up (fix list item 2): ImageIO types some real RAW files (public DNG/GPR files on
/// macOS 27.0.1) as camera RAW but reports no pixel size, because its RAW engine does not decode
/// them. For such a RAW the size comes from the RAW provider (CIRAWFilter's native size, no
/// pixels decoded) and, when the provider reports none, for a DNG from the size its IFDs declare
/// (``TIFFDNGProbe/mainImageSize(read:)``). Such a DNG then imports like a Tier C RAW (Develop's
/// own inspection decides whether it renders); every other RAW without a size stays refused.
///
/// S19d-1: standalone JPEG, HEIC/HEIF, TIFF and PNG files are accepted when ImageIO reads a
/// valid size, like a Tier C RAW; whether Develop can render one (CMYK, alpha, size…) is
/// decided later by the rendered provider's inspection, never here.
///
/// B1-E follow-up (fix list item 2): ImageIO types some real RAW files as camera RAW but
/// reports no pixel size on macOS 27.0.1. For such a RAW the size comes from the RAW provider
/// (CIRAWFilter's native size; metadata only, no pixel is decoded), so a file the provider can
/// decode imports. When the provider reports no size either (measured for the public DNG/GPR/SRW/
/// CR2/RAF samples in TestWork/S04/downloads: native size 0, decoder "None"), a DNG takes the size
/// its IFDs declare and is catalogued as an Unsupported RAW (ADR-098 item 8, as Lightroom imports
/// it; ``SourceSizeSource/dngDeclared``); every other such RAW stays refused with the RAW path's
/// size reason.
///
/// Rules:
/// - Dimensions are metadata-declared (C-6); outside 1…131072 → `unsupported`.
/// - Orientation: absent → 1; outside 1…8 → 1 and flagged.
/// - Capture time: Exif DateTimeOriginal (+ SubsecTimeOriginal) as floating local ms (C-9);
///   OffsetTimeOriginal kept separately when ImageIO exposes it (it does not for CR3 on
///   macOS 27: measured S03); never the file date.
/// - Lens: Exif `LensModel` exactly as written. Canon's numeric LensType is never read
///   (document 11). Empty strings and zero/negative numbers are omitted (the Viltrox).
public struct ImageIOMetadataReader: SourceMetadataReader {
    public init() {}

    public func readMetadata(at url: URL) -> SourceMetadataResult {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options) else {
            return .unsupported(.unreadable)
        }
        guard CGImageSourceGetStatus(source) == .statusComplete, CGImageSourceGetCount(source) > 0,
              var type = CGImageSourceGetType(source) as String?
        else {
            return .unsupported(.unreadable)
        }
        // A DNG ImageIO types as TIFF (its IFD0 is the raw image) is still a DNG (orchestrator decision 2026-10-17, B1-E R1):
        // it imports as a camera RAW and is recorded with the DNG type, as other DNGs are.
        if SourceKindProbe.isTIFFTypedDNG(type: type, fileURL: url) { type = SourceKindProbe.dngTypeIdentifier }
        // S19d-1 (ADR-047): the type ImageIO reads decides the kind, never the extension. A
        // camera RAW type imports as before; JPEG, HEIC/HEIF, TIFF and PNG import as rendered
        // photos; every other image type is reported with its per-format reason.
        let mediaKind: SourceMediaKind
        if let utType = UTType(type), utType.conforms(to: .rawImage) {
            mediaKind = .raw
        } else if let reason = RenderedFormat(typeIdentifier: type).importUnsupportedReason {
            return .unsupported(reason)
        } else {
            mediaKind = .rendered
        }
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any] else {
            return .unsupported(.unreadable)
        }
        let fileType = type
        let result = Self.metadata(from: properties, typeIdentifier: type, mediaKind: mediaKind) {
            Self.rawSizeWithoutImageIO(url: url, typeIdentifier: fileType)
        }
        // ADR-101: a camera RAW's in-file lens-correction facts, read once here from its own bytes.
        guard case .photo(var metadata) = result, metadata.mediaKind == .raw else { return result }
        metadata.embeddedLens = Self.embeddedLensFacts(url: url)
        return .photo(metadata)
    }

    /// ADR-101: the in-file lens-correction facts (``EmbeddedLensTagReader``; bounded reads of the
    /// header, IFDs and a few tag values). nil when the file cannot be opened.
    static func embeddedLensFacts(url: URL) -> EmbeddedLensFacts? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let tags = EmbeddedLensTagReader.read { offset, length in
            guard offset >= 0, length >= 0, (try? handle.seek(toOffset: UInt64(offset))) != nil,
                  let data = try? handle.read(upToCount: length), data.count == length else { return nil }
            return [UInt8](data)
        }
        return embeddedLensFacts(tags)
    }

    /// Parser facts → domain facts.
    static func embeddedLensFacts(_ tags: EmbeddedLensTagReader.Tags) -> EmbeddedLensFacts {
        let format: RawContainerFormat = switch tags.container {
        case .dng: .dng
        case .raf: .raf
        case .orf: .orf
        case .rw2: .rw2
        case .tiff: .tiff
        case .isobmff: .isobmff
        case .unknown: .unknown
        }
        return EmbeddedLensFacts(
            format: format, sonyDistortionCorrection: tags.sonyDistortionCorrection, nikonDistortionCorrection: tags.nikonDistortionCorrection,
            fujifilmGeometryNonZero: tags.fujifilmGeometryNonZero,
            dngOpcodeList3: tags.dngOpcodeList3?.map { EmbeddedLensFacts.DNGOpcode(id: $0.id, optional: $0.flags & 1 != 0) }
        )
    }

    /// The size of a camera RAW whose ImageIO properties carry none: the RAW provider's native size
    /// (CIRAWFilter reads the file's metadata; no pixel is decoded), else, for a DNG, the size its IFDs
    /// declare. Nil when neither knows one.
    static func rawSizeWithoutImageIO(url: URL, typeIdentifier: String) -> RawFallbackSize? {
        if let native = CIRAWFilterProvider.nativeSize(of: url) {
            return RawFallbackSize(width: native.width, height: native.height, source: .rawProvider)
        }
        guard typeIdentifier == SourceKindProbe.dngTypeIdentifier, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = TIFFDNGProbe.mainImageSize { offset, length in
            guard (try? handle.seek(toOffset: UInt64(offset))) != nil, let data = try? handle.read(upToCount: length), data.count == length else {
                return nil
            }
            return [UInt8](data)
        }
        // ADR-098 results item 8: Apple's RAW engine declares no size for this DNG, so it cannot decode it.
        return size.map { RawFallbackSize(width: $0.width, height: $0.height, source: .dngDeclared) }
    }

    /// A RAW size that did not come from ImageIO, and where it came from.
    struct RawFallbackSize: Equatable {
        let width: Int
        let height: Int
        let source: SourceSizeSource
    }

    /// Pure mapping from an ImageIO property dictionary (tested with synthetic dictionaries).
    /// `rawFallbackSize` is asked only for a camera RAW whose properties declare no size.
    static func metadata(from properties: [CFString: Any], typeIdentifier: String, mediaKind: SourceMediaKind = .raw,
                         rawFallbackSize: () -> RawFallbackSize? = { nil }) -> SourceMetadataResult {
        var width = integer(properties[kCGImagePropertyPixelWidth]) ?? 0
        var height = integer(properties[kCGImagePropertyPixelHeight]) ?? 0
        var sizeSource = SourceSizeSource.imageIO
        if mediaKind == .raw, properties[kCGImagePropertyPixelWidth] == nil || properties[kCGImagePropertyPixelHeight] == nil,
           let fallback = rawFallbackSize() {
            width = fallback.width
            height = fallback.height
            sizeSource = fallback.source
        }
        guard SourceImageMetadata.dimensionsAreValid(width: width, height: height) else {
            return .unsupported(.invalidDimensions)
        }
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let orientationRaw = integer(properties[kCGImagePropertyOrientation]) ?? integer(tiff[kCGImagePropertyTIFFOrientation])
        let orientation = SourceImageMetadata.normalizedOrientation(orientationRaw)
        let captureTime = (exif[kCGImagePropertyExifDateTimeOriginal] as? String).flatMap {
            FloatingCaptureTime.parse(dateTimeOriginal: $0, subsecond: exif[kCGImagePropertyExifSubsecTimeOriginal] as? String)
        }
        // ISOSpeedRatings[0]; CR3 files expose only ISOSpeed / RecommendedExposureIndex through
        // ImageIO on macOS 27 (measured S03), which carry the same value for these cameras.
        let isoCandidates: [Int?] = [
            (exif[kCGImagePropertyExifISOSpeedRatings] as? [Any])?.first.flatMap { integer($0) },
            integer(exif[kCGImagePropertyExifISOSpeed]),
            integer(exif[kCGImagePropertyExifRecommendedExposureIndex]),
        ]
        let iso = isoCandidates.compactMap { $0 }.first { $0 > 0 }
        var metadata = SourceImageMetadata(
            width: width, height: height, orientation: orientation.value, orientationInvalid: orientation.invalid,
            captureTime: captureTime,
            captureOffset: SourceImageMetadata.cleanedText(exif[kCGImagePropertyExifOffsetTimeOriginal] as? String),
            make: SourceImageMetadata.cleanedText(tiff[kCGImagePropertyTIFFMake] as? String),
            model: SourceImageMetadata.cleanedText(tiff[kCGImagePropertyTIFFModel] as? String),
            lensModel: SourceImageMetadata.cleanedText(exif[kCGImagePropertyExifLensModel] as? String),
            lensMake: SourceImageMetadata.cleanedText(exif[kCGImagePropertyExifLensMake] as? String),
            focalLength: SourceImageMetadata.positiveFinite(double(exif[kCGImagePropertyExifFocalLength])),
            fNumber: SourceImageMetadata.positiveFinite(double(exif[kCGImagePropertyExifFNumber])),
            exposureTime: SourceImageMetadata.positiveFinite(double(exif[kCGImagePropertyExifExposureTime])),
            iso: iso,
            typeIdentifier: typeIdentifier,
            embedded: embeddedDescriptive(from: properties, tiff: tiff),
            mediaKind: mediaKind
        )
        metadata.sizeSource = sizeSource
        return .photo(metadata)
    }

    /// S19c: the descriptive values the file declares. IPTC first (title, caption, creator,
    /// copyright, location, keywords), then the TIFF tags cameras write (Artist, Copyright,
    /// ImageDescription). Whether ImageIO exposes them for a given RAW format is a property of
    /// the OS decoder (unmeasured for CR3 in phase 1); an absent value is simply absent.
    static func embeddedDescriptive(from properties: [CFString: Any], tiff: [CFString: Any]) -> EmbeddedDescriptive? {
        let iptc = properties[kCGImagePropertyIPTCDictionary] as? [CFString: Any] ?? [:]
        func text(_ value: Any?) -> String? {
            switch value {
            case let string as String: return string
            // IPTC repeatable values (By-line) arrive as arrays.
            case let list as [Any]: return FileDescriptiveValue.joined(list.compactMap { $0 as? String })
            default: return nil
            }
        }
        var fields: [DescriptiveField: String] = [:]
        fields[.title] = text(iptc[kCGImagePropertyIPTCObjectName])
        // One precedence rule with the export's embedded side (S21e): IPTC first, else TIFF/Exif.
        fields[.caption] = FileDescriptiveValue.preferred(iptc: text(iptc[kCGImagePropertyIPTCCaptionAbstract]),
                                                          exif: text(tiff[kCGImagePropertyTIFFImageDescription]))
        fields[.creator] = FileDescriptiveValue.preferred(iptc: text(iptc[kCGImagePropertyIPTCByline]),
                                                          exif: text(tiff[kCGImagePropertyTIFFArtist]))
        fields[.copyright] = FileDescriptiveValue.preferred(iptc: text(iptc[kCGImagePropertyIPTCCopyrightNotice]),
                                                            exif: text(tiff[kCGImagePropertyTIFFCopyright]))
        fields[.sublocation] = text(iptc[kCGImagePropertyIPTCSubLocation])
        fields[.city] = text(iptc[kCGImagePropertyIPTCCity])
        fields[.state] = text(iptc[kCGImagePropertyIPTCProvinceState])
        fields[.country] = text(iptc[kCGImagePropertyIPTCCountryPrimaryLocationName])
        let keywords: [String]
        switch iptc[kCGImagePropertyIPTCKeywords] {
        case let list as [Any]: keywords = list.compactMap { $0 as? String }
        case let single as String: keywords = [single]
        default: keywords = []
        }
        let embedded = EmbeddedDescriptive(fields: fields, keywords: keywords)
        return embedded.isEmpty ? nil : embedded
    }

    static func integer(_ value: Any?) -> Int? {
        switch value {
        case let number as NSNumber:
            let double = number.doubleValue
            guard double.isFinite, double.rounded() == double, abs(double) <= Double(Int32.max) else { return nil }
            return number.intValue
        case let text as String:
            return Int(text)
        default:
            return nil
        }
    }

    static func double(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber: number.doubleValue
        case let text as String: Double(text)
        default: nil
        }
    }
}
