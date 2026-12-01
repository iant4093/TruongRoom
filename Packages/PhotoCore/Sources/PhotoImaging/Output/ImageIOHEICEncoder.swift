import CoreGraphics
import Foundation
import ImageIO
import PhotoContracts
import PhotoDomain

/// HEIC through ImageIO (S21 brief 2.1; ADR-052): 8-bit, or 10-bit from the 16-bit raster (ImageIO
/// reduces it; the stream depth is read back from `hvcC` and a mismatch fails the item), lossy
/// only, quality 0…100 (default 90), the chosen space's color tag, upright pixels with orientation
/// 1 (no rotation). ADR-089 item 1: like AVIF (ADR-038 item 1), sRGB is written by ImageIO as
/// unspecified CICP (`nclx 2/2/6`) with no ICC profile (observed on macOS 27.0.1, also when the
/// image's space is built from the sRGB ICC data); the other spaces carry their ICC profile, and
/// HEIC's default space is Display P3. Encoded in memory and only then written to the destination (C21-6), so a
/// failed Finalize leaves nothing behind.
public struct ImageIOHEICEncoder: ImageEncoder {
    public init() {}

    public var formatID: String { ExportFormat.heic.rawValue }
    public var identity: String { "imageio.heic/\(OSRawIdentity.current)" }

    public var capabilities: EncoderCapabilities {
        EncoderCapabilities(
            bitDepths: [8, 10], colorEncodings: [.icc, .unspecifiedMeansSRGB], colorProfiles: [ExportSettings.srgbProfileID], alpha: false, lossless: false,
            lossy: true, metadataContainers: ["exif", "xmp"], writesOrientationBox: true, maximumEffortAtFullResolution: nil,
            sinks: [.dataConsumer], metadataPolicies: Set(ExportMetadataPolicy.allCases),
            colorSpaces: Set(ExportFormat.heic.colorSpaces(bitDepth: 10))
        )
    }

    public func validate(_ settings: ExportSettings) throws(PhotoError) {
        guard settings.format == .heic else { throw PhotoError(.unsupportedOperation, safeDiagnostic: "the HEIC encoder got \(settings.format.rawValue)") }
        try settings.validate()
    }

    public func estimate(width: Int, height: Int, settings: ExportSettings) -> (outputBytes: Int64, residentBytes: Int) {
        // Seed until M21-1: the AVIF figure Q17 measured (≤ 0.34 GiB for 32 MP ≈ 11 B/px) plus the
        // encoded bytes held in memory before they are written.
        let output = ExportItemDescriptor.outputEstimateBytes(width: width, height: height, settings: settings)
        return (output, width * height * 12 + Int(output))
    }

    public func encode(
        _ raster: OutputRaster, metadata: OutputMetadata, settings: ExportSettings, sink: EncoderSink, isCancelled: @Sendable () -> Bool
    ) throws -> EncodedFacts {
        try validate(settings)
        try ImageIOEncoding.checkInputs(raster, settings: settings, isCancelled: isCancelled)
        let start = MetalRenderContext.now()
        let image = try ImageIOEncoding.makeImage(raster)
        let properties = ImageIOEncoding.destinationProperties(metadata, quality: settings.imageIOQuality ?? 0.9, ppi: settings.resize.ppi)
        try withExtendedLifetime(raster) {
            try ImageIOEncoding.writeThroughMemory(image, typeIdentifier: "public.heic", properties: properties, sink: sink,
                                                   reserveBytes: raster.byteCount + (1 << 20), xmp: try OutputXMP.checkedImageIOXMP(metadata))
        }
        let unspecified = raster.colorEncoding == .srgb
        return EncodedFacts(encoderIdentity: identity, chromaSubsampling: nil, milliseconds: ImageIOEncoding.milliseconds(since: start),
                            writtenFields: metadata.presentFieldNames, colorTag: unspecified ? ImageIOAVIFEncoder.unspecifiedSRGBTag : "icc",
                            embeddedICCSHA256: unspecified ? nil : OutputColorSpaces.iccSHA256Hex(raster.colorEncoding))
    }
}
