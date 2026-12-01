import CoreGraphics
import Foundation
import ImageIO
import PhotoDomain
import PhotoParsers
import UniformTypeIdentifiers

/// Whether ImageIO reads a file as a camera RAW image, a rendered image, or not at all. The
/// type comes from the file's bytes (`CGImageSourceGetType`), never from its extension.
enum SourceKindProbe {
    enum Kind: Sendable, Hashable {
        case raw
        case rendered
        /// ImageIO cannot open the file or reads no type.
        case unknown
    }

    static func kind(ofTypeIdentifier type: String?) -> Kind {
        guard let type, let utType = UTType(type) else { return type == nil ? .unknown : .rendered }
        return utType.conforms(to: .rawImage) ? .raw : .rendered
    }

    /// The type identifier recorded for a DNG that ImageIO typed as TIFF (what ImageIO reports for other DNGs).
    static let dngTypeIdentifier = "com.adobe.raw-image"

    /// The kind of a file whose ImageIO type is `type`, with the DNG rule (orchestrator decision 2026-10-17, B1-E R1): a
    /// TIFF-typed file whose IFD0 carries DNGVersion (50706) is a DNG, so a camera RAW, whatever ImageIO calls it.
    static func kind(ofTypeIdentifier type: String?, fileURL: URL) -> Kind {
        let byType = kind(ofTypeIdentifier: type)
        if byType == .rendered, isTIFFTypedDNG(type: type, fileURL: fileURL) { return .raw }
        return byType
    }

    /// True for a file ImageIO types as TIFF whose IFD0 has the DNGVersion tag (bounded header read, no pixel).
    static func isTIFFTypedDNG(type: String?, fileURL: URL) -> Bool {
        guard let type, let utType = UTType(type), utType.conforms(to: .tiff), let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return false
        }
        defer { try? handle.close() }
        return TIFFDNGProbe.hasDNGVersion { offset, length in
            guard (try? handle.seek(toOffset: UInt64(offset))) != nil, let data = try? handle.read(upToCount: length), data.count == length else {
                return nil
            }
            return [UInt8](data)
        }
    }

    /// Header only: no pixel is decoded and nothing is cached.
    static func kind(of url: URL) -> Kind {
        guard let source = RenderedHeaderReader.makeSource(url) else { return .unknown }
        return kind(ofTypeIdentifier: CGImageSourceGetType(source) as String?, fileURL: url)
    }
}

/// Reads a ``RenderedHeader`` through ImageIO: container status, image count and the first
/// image's property dictionary. It never asks ImageIO for an image or a thumbnail, so no
/// pixel memory is allocated here (ADR-047: declared dimensions are checked before any
/// decode; Q07.R15 measured a 28.9 GB peak from an 8 KB TIFF).
enum RenderedHeaderReader {
    static func makeSource(_ url: URL) -> CGImageSource? {
        CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
    }

    /// The profile name ImageIO reports for an RGB JPEG it has no color information for.
    static let imageIOAssumedJPEGProfile = "sRGB IEC61966-2.1"
    /// How much of a JPEG's head is scanned for color tags (every header segment of ordinary
    /// files lies well within it; a longer header leaves ImageIO's report unchanged).
    static let jpegHeaderScanBytes = 2 << 20

    /// nil when ImageIO reads no type from the file. `fileURL` is the file `source` was made
    /// from (a JPEG's head is read from it once to tell "sRGB" from "untagged"; previews, which
    /// do not care, pass `resolveUntagged: false` and skip that read).
    static func header(of source: CGImageSource, fileURL: URL, resolveUntagged: Bool = true) -> RenderedHeader? {
        guard let type = CGImageSourceGetType(source) as String? else { return nil }
        let count = CGImageSourceGetCount(source)
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        let properties = count > 0 ? CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any] : nil
        let parsed = Self.header(typeIdentifier: type, imageCount: count,
                                 statusComplete: CGImageSourceGetStatus(source) == .statusComplete && properties != nil,
                                 properties: properties ?? [:])
        // ImageIO names sRGB for a JPEG without any color information. Only in exactly that
        // case (its assumption equals ours, so the pixels are the same either way) the file's
        // own header decides whether the label is "sRGB" or "untagged, assumed sRGB".
        if resolveUntagged, parsed.format == .jpeg, parsed.colorModel == "RGB", parsed.profileName == imageIOAssumedJPEGProfile,
           jpegIsUntagged(fileURL) {
            return parsed.withProfileName(nil)
        }
        return parsed
    }

    /// True when the JPEG's header segments carry neither an ICC profile nor an Exif color
    /// space (PhotoParsers' bounded scanner over at most ``jpegHeaderScanBytes``). Any read or
    /// parse problem answers false: ImageIO's report stands.
    static func jpegIsUntagged(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: jpegHeaderScanBytes), !head.isEmpty else { return false }
        return (try? JPEGColorTagScanner.scan([UInt8](head)))?.isUntagged ?? false
    }

    /// Pure mapping from an ImageIO property dictionary (tested with synthetic dictionaries).
    static func header(typeIdentifier: String, imageCount: Int, statusComplete: Bool, properties: [CFString: Any]) -> RenderedHeader {
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let orientationRaw = ImageIOMetadataReader.integer(properties[kCGImagePropertyOrientation])
            ?? ImageIOMetadataReader.integer(tiff[kCGImagePropertyTIFFOrientation])
        return RenderedHeader(
            typeIdentifier: typeIdentifier, imageCount: imageCount, statusComplete: statusComplete,
            pixelWidth: ImageIOMetadataReader.integer(properties[kCGImagePropertyPixelWidth]) ?? 0,
            pixelHeight: ImageIOMetadataReader.integer(properties[kCGImagePropertyPixelHeight]) ?? 0,
            orientation: SourceImageMetadata.normalizedOrientation(orientationRaw).value,
            bitsPerComponent: ImageIOMetadataReader.integer(properties[kCGImagePropertyDepth]) ?? 0,
            colorModel: SourceImageMetadata.cleanedText(properties[kCGImagePropertyColorModel] as? String),
            hasAlpha: flag(properties[kCGImagePropertyHasAlpha]),
            isIndexed: flag(properties[kCGImagePropertyIsIndexed]),
            isFloat: flag(properties[kCGImagePropertyIsFloat]),
            profileName: SourceImageMetadata.cleanedText(properties[kCGImagePropertyProfileName] as? String),
            hasGainMap: false
        )
    }

    static func flag(_ value: Any?) -> Bool {
        (value as? NSNumber)?.boolValue ?? false
    }

    /// Whether the first image carries an HDR gain map (Apple's or ISO 21496-1). ImageIO
    /// returns the auxiliary image's data to answer, so this is asked only for a file that
    /// already passed the size checks, and only for the families that can carry one.
    static func gainMapPresent(_ source: CGImageSource, format: RenderedFormat) -> Bool {
        guard format == .heif || format == .jpeg else { return false }
        return autoreleasepool {
            CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil
                || CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil
        }
    }
}
