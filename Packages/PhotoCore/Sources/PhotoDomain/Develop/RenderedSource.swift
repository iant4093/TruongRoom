import Foundation

/// The identity of the rendered-format (non-RAW) provider (ADR-047; S19 brief section 5.5).
/// It is recorded in recipes (`{"provider":"imageio-rendered","version":1}`), decode
/// configurations, preview cache keys and export dependency hashes. Bump `version` when the
/// provider's decode policy changes (color handling, image selection, orientation).
public enum RenderedProviderIdentity {
    public static let providerID = "imageio-rendered"
    public static let version = 1
    /// INT-2 (orchestrator decision 2026-10-03, rehearsal item 3): the reason a RAW-only
    /// provider-stage row (white balance in kelvin, provider noise reduction) gives for a photo
    /// whose provider is this one. Whether the row is unavailable is still the provider's own
    /// capability answer (``RawInspection/supports(_:renderingDecoder:)``); this is only its wording.
    public static let rawOnlyRowReason = "Not available for JPEG/HEIC/TIFF/PNG files"
    /// The same reason inside an error's safe diagnostic (batch B1-G): ``PhotoError/sanitizedDiagnostic(_:)`` turns every
    /// token holding "/" into `<path>`, so the row's wording would arrive as "Not available for <path> files".
    public static let rawOnlyDiagnosticReason = "Not available for JPEG, HEIC, TIFF or PNG files"
}

/// Whether a source is a camera RAW file or a rendered file (JPEG, HEIC/HEIF, TIFF, PNG),
/// decided from the type ImageIO reads from the file's bytes, never from its extension.
public enum SourceMediaKind: String, Sendable, Hashable, Codable {
    case raw
    case rendered
}

/// A rendered format family, from the ImageIO type identifier (S19 brief section 5.5
/// "Formats"). JPEG, HEIC/HEIF, TIFF and PNG are supported (ADR-037 item 4, document 11).
/// AVIF, JPEG XL, WebP, GIF, BMP and PSD are recognized and stay unsupported with a
/// per-format reason; everything else is `other`.
public enum RenderedFormat: String, Sendable, Hashable, Codable, CaseIterable {
    case jpeg
    case heif
    case tiff
    case png
    case avif
    case jpegXL
    case webP
    case gif
    case bmp
    case psd
    case other

    public init(typeIdentifier: String) {
        switch typeIdentifier.lowercased() {
        case "public.jpeg": self = .jpeg
        case "public.heic", "public.heif": self = .heif
        case "public.tiff": self = .tiff
        case "public.png": self = .png
        case "public.avif", "public.avis": self = .avif
        case "public.jpeg-xl": self = .jpegXL
        case "org.webmproject.webp", "public.webp": self = .webP
        case "com.compuserve.gif": self = .gif
        case "com.microsoft.bmp": self = .bmp
        case "com.adobe.photoshop-image": self = .psd
        default: self = .other
        }
    }

    /// JPEG, HEIC/HEIF, TIFF and PNG.
    public var isSupportedFamily: Bool {
        switch self {
        case .jpeg, .heif, .tiff, .png: true
        case .avif, .jpegXL, .webP, .gif, .bmp, .psd, .other: false
        }
    }

    public var displayName: String {
        switch self {
        case .jpeg: "JPEG"
        case .heif: "HEIC/HEIF"
        case .tiff: "TIFF"
        case .png: "PNG"
        case .avif: "AVIF"
        case .jpegXL: "JPEG XL"
        case .webP: "WebP"
        case .gif: "GIF"
        case .bmp: "BMP"
        case .psd: "PSD"
        case .other: "image"
        }
    }

    /// Why Develop cannot render a file of this family, or nil for a supported family.
    public var developUnsupportedReason: RawUnsupportedReason? {
        switch self {
        case .jpeg, .heif, .tiff, .png: nil
        case .avif: .renderedFormatAVIF
        case .jpegXL: .renderedFormatJPEGXL
        case .webP: .renderedFormatWebP
        case .gif: .renderedFormatGIF
        case .bmp: .renderedFormatBMP
        case .psd: .renderedFormatPSD
        case .other: .renderedFormatOther
        }
    }

    /// Why import does not catalog a file of this family, or nil for a supported family.
    public var importUnsupportedReason: UnsupportedReason? {
        switch self {
        case .jpeg, .heif, .tiff, .png: nil
        case .avif: .formatAVIF
        case .jpegXL: .formatJPEGXL
        case .webP: .formatWebP
        case .gif: .formatGIF
        case .bmp: .formatBMP
        case .psd: .formatPSD
        case .other: .renderedFormat
        }
    }
}

/// What ImageIO reports about a rendered file from its header, before any pixel is decoded.
/// Every decision about a rendered source (supported or not, memory estimate, notes) is a
/// pure function of this value (``RenderedInspectionRule``), so it is tested without files.
public struct RenderedHeader: Sendable, Hashable {
    public let typeIdentifier: String
    /// Images in the container (multi-page TIFF, HEIF collections). 0 when none is readable.
    public let imageCount: Int
    /// ImageIO read the container and the first image's header completely.
    public let statusComplete: Bool
    /// Unoriented size of the first image, as declared by the file (0 when absent).
    public let pixelWidth: Int
    public let pixelHeight: Int
    /// The file's orientation tag normalized to 1…8 (absent or invalid → 1).
    public let orientation: Int
    /// Bits per component as declared (0 when absent).
    public let bitsPerComponent: Int
    /// ImageIO's color model name ("RGB", "Gray", "CMYK", "Lab"), nil when absent.
    public let colorModel: String?
    /// The file declares an alpha channel (it may still be fully opaque; see ``RenderedInspectionRule``).
    public let hasAlpha: Bool
    public let isIndexed: Bool
    public let isFloat: Bool
    /// The embedded (or format-implied) color profile's name; nil for an untagged file.
    public let profileName: String?
    /// The file carries an HDR gain map (Apple or ISO 21496-1 auxiliary image).
    public let hasGainMap: Bool

    public init(
        typeIdentifier: String, imageCount: Int, statusComplete: Bool, pixelWidth: Int, pixelHeight: Int, orientation: Int,
        bitsPerComponent: Int, colorModel: String?, hasAlpha: Bool, isIndexed: Bool, isFloat: Bool, profileName: String?,
        hasGainMap: Bool
    ) {
        self.typeIdentifier = typeIdentifier
        self.imageCount = imageCount
        self.statusComplete = statusComplete
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.orientation = orientation
        self.bitsPerComponent = bitsPerComponent
        self.colorModel = colorModel
        self.hasAlpha = hasAlpha
        self.isIndexed = isIndexed
        self.isFloat = isFloat
        self.profileName = profileName
        self.hasGainMap = hasGainMap
    }

    public var format: RenderedFormat { RenderedFormat(typeIdentifier: typeIdentifier) }
    /// Declared pixels (0 when a dimension is missing; never overflows: callers bound the
    /// dimensions to 131072 first).
    public var pixelCount: Int {
        guard pixelWidth > 0, pixelHeight > 0 else { return 0 }
        return pixelWidth.multipliedReportingOverflow(by: pixelHeight).overflow ? Int.max : pixelWidth * pixelHeight
    }

    /// No color profile is embedded or implied by the file: rendered as sRGB and labeled so.
    public var isUntagged: Bool { profileName == nil }

    /// The same header with another profile name (nil: the file itself names no color space).
    public func withProfileName(_ name: String?) -> RenderedHeader {
        RenderedHeader(
            typeIdentifier: typeIdentifier, imageCount: imageCount, statusComplete: statusComplete, pixelWidth: pixelWidth,
            pixelHeight: pixelHeight, orientation: orientation, bitsPerComponent: bitsPerComponent, colorModel: colorModel,
            hasAlpha: hasAlpha, isIndexed: isIndexed, isFloat: isFloat, profileName: name, hasGainMap: hasGainMap
        )
    }

    /// The same header with the gain-map fact, which is probed only after the size checks pass.
    public func withGainMap(_ present: Bool) -> RenderedHeader {
        RenderedHeader(
            typeIdentifier: typeIdentifier, imageCount: imageCount, statusComplete: statusComplete, pixelWidth: pixelWidth,
            pixelHeight: pixelHeight, orientation: orientation, bitsPerComponent: bitsPerComponent, colorModel: colorModel,
            hasAlpha: hasAlpha, isIndexed: isIndexed, isFloat: isFloat, profileName: profileName, hasGainMap: present
        )
    }
}

/// The pre-decode limits of the rendered provider (ADR-047: "checks declared dimensions and
/// pixel-count caps before any decode"; Q07.R15 measured ImageIO allocating 28.9 GB from an
/// 8 KB TIFF).
public struct RenderedLimits: Sendable, Hashable {
    /// 2^28 pixels (S19 brief section 5.5).
    public static let standardMaximumPixels = 268_435_456
    public static let standardMaximumDimension = SourceImageMetadata.maximumDimension
    /// The seed estimate of a decode's peak memory: the decoded bitmap (four samples per
    /// pixel at the file's depth), twice (ImageIO's decode plus Core Image's upload).
    /// **Unmeasured**: phase 2 measures it and the scheduler's `EstimateBook` refines it.
    public static let decodedCopies = 2

    public var maximumPixels: Int
    public var maximumDimension: Int
    /// A source whose decode estimate exceeds this can never be admitted on this Mac in this
    /// build (the footprint budget minus the refusal margin, from the S07 admission constants).
    public var memoryCeilingBytes: Int
    /// A file preview (grid thumbnail, placeholder) is made only when its decode estimate is at
    /// most this: previews are decoded two at a time off the heavy lane, outside admission, so
    /// they get a much smaller allowance than a Develop decode (512 MiB: a 64-megapixel 8-bit
    /// or a 32-megapixel 16-bit PNG/TIFF/HEIC). A larger file shows "no file preview" until
    /// Develop has rendered it. **Unmeasured** seed, like the decode estimate.
    public var previewCeilingBytes: Int

    public static let standardPreviewCeilingBytes = 512 << 20

    public init(maximumPixels: Int = RenderedLimits.standardMaximumPixels, maximumDimension: Int = RenderedLimits.standardMaximumDimension,
                memoryCeilingBytes: Int, previewCeilingBytes: Int = RenderedLimits.standardPreviewCeilingBytes) {
        self.maximumPixels = maximumPixels
        self.maximumDimension = maximumDimension
        self.memoryCeilingBytes = memoryCeilingBytes
        self.previewCeilingBytes = previewCeilingBytes
    }

    /// `pixels × 4 samples × bytes per sample × 2 copies`, saturating.
    public static func decodeEstimateBytes(pixels: Int, bitsPerComponent: Int) -> Int {
        // 1…8 bits → 1 byte, 9…16 → 2, 32-bit float → 4; an undeclared depth counts as 1 byte.
        let bytesPerSample = min(8, max(1, (bitsPerComponent + 7) / 8))
        let perPixel = 4 * bytesPerSample * decodedCopies
        let product = max(0, pixels).multipliedReportingOverflow(by: perPixel)
        return product.overflow ? Int.max : product.partialValue
    }
}

/// A fact about a supported rendered source that the user is told (S19 brief section 5.5).
public enum RenderedSourceNote: String, Sendable, Hashable, Codable, CaseIterable {
    /// No color profile: rendered as sRGB.
    case untaggedAssumedSRGB
    /// A gray file with no color profile: rendered with the gray space ImageIO gives its
    /// bitmap (not converted by us, so it is not called sRGB).
    case untaggedGray
    /// The container holds several images: the first one is used.
    case multiImageFirstUsed
    /// An HDR gain map is present: only the SDR base image is rendered.
    case gainMapIgnored

    public var text: String {
        switch self {
        case .untaggedAssumedSRGB: "untagged, assumed sRGB"
        case .untaggedGray: "untagged grayscale, macOS default gray"
        case .multiImageFirstUsed: "several images in the file; the first is used"
        case .gainMapIgnored: "HDR gain map ignored; the SDR base image is rendered"
        }
    }
}

/// What the rendered provider read about a source (reported with its inspection).
public struct RenderedSourceFacts: Sendable, Hashable {
    public let format: RenderedFormat
    public let typeIdentifier: String
    public let bitsPerComponent: Int
    public let colorModel: String?
    public let profileName: String?
    public let imageCount: Int
    public let notes: [RenderedSourceNote]

    public init(header: RenderedHeader, notes: [RenderedSourceNote]) {
        format = header.format
        typeIdentifier = header.typeIdentifier
        bitsPerComponent = header.bitsPerComponent
        colorModel = header.colorModel
        profileName = header.profileName
        imageCount = header.imageCount
        self.notes = notes
    }

    /// "JPEG, 8-bit, sRGB IEC61966-2.1" / "PNG, 16-bit, untagged, assumed sRGB".
    public var summary: String {
        var parts = [format.displayName]
        if bitsPerComponent > 0 { parts.append("\(bitsPerComponent)-bit") }
        if colorModel == "Gray" { parts.append("grayscale") }
        if let profileName { parts.append(profileName) }
        return (parts + notes.map(\.text)).joined(separator: ", ")
    }
}

/// The rendered provider's decision rule (S19 brief section 5.5 "Inspect"), a pure function
/// of the header. The order is fixed: format, readability, declared size and pixel cap, then
/// color model, palette, alpha, sample type and depth, and last the memory estimate. Every
/// size check comes before any property that could need image data.
///
/// Alpha: a file that **declares** an alpha channel is unsupported, even when every pixel is
/// opaque. Proving opacity needs a full decode, and a thumbnail cannot prove it; the brief's
/// rule is "never silently flattened" (C19-5), so the conservative reading is used and the
/// reason says "alpha channel".
public enum RenderedInspectionRule {
    public static let supportedColorModels: Set<String> = ["RGB", "Gray"]
    public static let supportedBitDepths: ClosedRange<Int> = 1...16

    public static func decodability(_ header: RenderedHeader, limits: RenderedLimits) -> RawDecodability {
        if let reason = header.format.developUnsupportedReason { return .unsupported(reason) }
        guard header.statusComplete, header.imageCount >= 1 else { return .unsupported(.renderedUndecodable) }
        guard (1...limits.maximumDimension).contains(header.pixelWidth), (1...limits.maximumDimension).contains(header.pixelHeight) else {
            return .unsupported(.renderedInvalidSize)
        }
        guard header.pixelCount <= limits.maximumPixels else { return .unsupported(.renderedTooManyPixels) }
        switch header.colorModel {
        case "CMYK"?: return .unsupported(.renderedCMYK)
        case "Lab"?: return .unsupported(.renderedLab)
        case let model?: if !supportedColorModels.contains(model) { return .unsupported(.renderedColorModel) }
        case nil: return .unsupported(.renderedColorModel)
        }
        if header.isIndexed { return .unsupported(.renderedIndexedColor) }
        if header.hasAlpha { return .unsupported(.renderedTransparency) }
        if header.isFloat { return .unsupported(.renderedFloatSamples) }
        guard supportedBitDepths.contains(header.bitsPerComponent) else { return .unsupported(.renderedBitDepth) }
        let estimate = RenderedLimits.decodeEstimateBytes(pixels: header.pixelCount, bitsPerComponent: header.bitsPerComponent)
        guard estimate <= limits.memoryCeilingBytes else { return .unsupported(.renderedOverMemoryEstimate) }
        return .decodable
    }

    /// Whether a bounded ImageIO thumbnail ("file preview") may be made of the file: a
    /// supported family that is readable and within the size, pixel and preview-memory limits.
    /// Color model, palette, alpha and sample type do not matter here (the preview is ImageIO's
    /// own conversion and is labeled as such), so a CMYK or transparent file still has a
    /// preview while Develop shows it as unsupported. An oversized file never has one.
    ///
    /// A JPEG is counted at a quarter of its pixels: its decoder scales by at least two per
    /// side while decoding whenever the thumbnail is at most half the image, which is the only
    /// case where the size matters (an assumption about ImageIO's JPEG path, to be measured).
    public static func previewAllowed(_ header: RenderedHeader, limits: RenderedLimits) -> Bool {
        guard header.format.isSupportedFamily, header.statusComplete, header.imageCount >= 1,
              (1...limits.maximumDimension).contains(header.pixelWidth), (1...limits.maximumDimension).contains(header.pixelHeight),
              header.pixelCount <= limits.maximumPixels
        else { return false }
        let bits = header.isFloat ? 32 : header.bitsPerComponent
        let pixels = header.format == .jpeg ? (header.pixelCount + 3) / 4 : header.pixelCount
        return RenderedLimits.decodeEstimateBytes(pixels: pixels, bitsPerComponent: bits) <= min(limits.memoryCeilingBytes, limits.previewCeilingBytes)
    }

    /// The notes of a decodable source, in a fixed order.
    public static func notes(_ header: RenderedHeader) -> [RenderedSourceNote] {
        var notes: [RenderedSourceNote] = []
        if header.isUntagged { notes.append(header.colorModel == "Gray" ? .untaggedGray : .untaggedAssumedSRGB) }
        if header.imageCount > 1 { notes.append(.multiImageFirstUsed) }
        if header.hasGainMap { notes.append(.gainMapIgnored) }
        return notes
    }

    /// The provider "controls" recorded in the decode configuration (hashed into cache keys),
    /// so a change of the color assumption, the image used or the depth changes the key.
    public static func configurationControls(_ header: RenderedHeader) -> [ProviderControl] {
        [
            ProviderControl(name: "renderedAssumedSRGB", supported: true, value: header.isUntagged ? 1 : 0),
            ProviderControl(name: "renderedBitsPerComponent", supported: true, value: Double(header.bitsPerComponent)),
            ProviderControl(name: "renderedGainMapIgnored", supported: true, value: header.hasGainMap ? 1 : 0),
            ProviderControl(name: "renderedImageIndex", supported: true, value: 0),
        ]
    }
}
