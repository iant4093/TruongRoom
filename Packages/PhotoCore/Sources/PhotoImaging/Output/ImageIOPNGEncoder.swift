import CoreGraphics
import Foundation
import ImageIO
import PhotoContracts
import PhotoDomain

/// PNG through ImageIO (S21 brief 2.1): 8 or 16 bits per sample, RGB without alpha, always
/// lossless, not interlaced, ImageIO's default filter, the chosen space's color tag, upright
/// pixels. The metadata of the policy is handed to ImageIO as for the other formats; whether its
/// PNG writer stores Exif in an `eXIf` chunk or only as XMP is measured in M21-3 (the independent
/// verifier reads both; fields that reach neither are reported, not assumed).
public struct ImageIOPNGEncoder: ImageEncoder {
    public init() {}

    public var formatID: String { ExportFormat.png.rawValue }
    public var identity: String { "imageio.png/\(OSRawIdentity.current)" }

    public var capabilities: EncoderCapabilities {
        EncoderCapabilities(
            bitDepths: [8, 16], colorEncodings: [.icc], colorProfiles: [ExportSettings.srgbProfileID], alpha: false, lossless: true,
            lossy: false, metadataContainers: ["exif", "xmp"], writesOrientationBox: false, maximumEffortAtFullResolution: nil,
            sinks: [.dataConsumer], metadataPolicies: Set(ExportMetadataPolicy.allCases),
            colorSpaces: Set(ExportFormat.png.colorSpaces(bitDepth: 16))
        )
    }

    public func validate(_ settings: ExportSettings) throws(PhotoError) {
        guard settings.format == .png else { throw PhotoError(.unsupportedOperation, safeDiagnostic: "the PNG encoder got \(settings.format.rawValue)") }
        try settings.validate()
    }

    public func estimate(width: Int, height: Int, settings: ExportSettings) -> (outputBytes: Int64, residentBytes: Int) {
        // Unmeasured until M21-1: one more copy of the raster for the filter and deflate stages.
        let output = ExportItemDescriptor.outputEstimateBytes(width: width, height: height, settings: settings)
        return (output, width * height * 3 * (settings.bitDepth > 8 ? 2 : 1))
    }

    public func encode(
        _ raster: OutputRaster, metadata: OutputMetadata, settings: ExportSettings, sink: EncoderSink, isCancelled: @Sendable () -> Bool
    ) throws -> EncodedFacts {
        try validate(settings)
        try ImageIOEncoding.checkInputs(raster, settings: settings, isCancelled: isCancelled)
        let start = MetalRenderContext.now()
        let image = try ImageIOEncoding.makeImage(raster)
        var properties = ImageIOEncoding.destinationProperties(metadata, quality: nil, ppi: settings.resize.ppi)
        var png: [CFString: Any] = [kCGImagePropertyPNGInterlaceType: 0, kCGImagePropertyPNGSoftware: metadata.software]
        if let value = metadata.copyright { png[kCGImagePropertyPNGCopyright] = value }
        if let value = metadata.artist { png[kCGImagePropertyPNGAuthor] = value }
        properties[kCGImagePropertyPNGDictionary] = png
        _ = try withExtendedLifetime(raster) {
            // The one block the output is written into (S06 review F1): a PNG of incompressible data is
            // the raster plus a filter byte per row and the stored-block framing.
            try ImageIOEncoding.write(image, typeIdentifier: "public.png", properties: properties, sink: sink,
                                      reserveBytes: raster.byteCount + raster.byteCount / 64 + (1 << 20),
                                      xmp: try OutputXMP.checkedImageIOXMP(metadata))
        }
        return EncodedFacts(encoderIdentity: identity, chromaSubsampling: nil, milliseconds: ImageIOEncoding.milliseconds(since: start),
                            writtenFields: metadata.presentFieldNames, colorTag: "icc",
                            embeddedICCSHA256: OutputColorSpaces.iccSHA256Hex(raster.colorEncoding))
    }
}
