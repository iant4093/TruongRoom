import CoreGraphics
import Foundation
import ImageIO
import PhotoContracts
import PhotoDomain

/// AVIF through Apple ImageIO, with every limit of ADR-038 item 1 and ADR-052 (Q17 evidence):
///
/// - **Display P3 by default**, which ImageIO tags with an ICC profile; Rec. 2020 and Adobe RGB are
///   ICC-tagged too (Adobe RGB's tag is verified per file, M21-3);
/// - **sRGB is written with unspecified CICP (`nclx 2/2/6`) and no ICC profile**: readers treat
///   that as sRGB by convention, and the Color section says so;
/// - **8-bit, or 10-bit from the 16-bit raster; 4:2:0 only**; no 12-bit, no 4:4:4;
/// - **no lossless mode**: ``ExportSettings/validate()`` refuses it, and the quality handed to
///   ImageIO is **never 1.0** (100 is written as 0.99; at 1.0 Finalize fails and leaves a 0-byte file);
/// - **orientation 1, pixels upright**: ImageIO writes no rotation box, so a tag would be ignored;
/// - **even width and height only** (ADR-128 item 1, Beta 1 stopgap): ImageIO writes a 512 × 512
///   4:2:0 grid, and MIAF §7.3.11.4.2 requires the grid's output edges to be even (libavif refuses
///   an odd one). The planners refuse such an item before it runs (``ExportSettings/outputSize(sourceWidth:sourceHeight:)``),
///   and ``refuseOddEdges(width:height:)`` refuses a raster here too; nothing is resized or padded;
/// - **encoded in memory, then written** (C21-6): when Finalize fails nothing was created, so there
///   is nothing to delete; a write error afterwards removes the item's own temporary as for every format.
public struct ImageIOAVIFEncoder: ImageEncoder {
    /// The largest quality ImageIO's AVIF writer accepts (Q17).
    public static let maximumQuality = 0.99
    public static let unspecifiedSRGBTag = "nclx 2/2/6 (unspecified = sRGB), no ICC"

    public init() {}

    public var formatID: String { ExportFormat.avif.rawValue }
    public var identity: String { "imageio.avif/\(OSRawIdentity.current)" }

    public var capabilities: EncoderCapabilities {
        EncoderCapabilities(
            bitDepths: [8, 10], colorEncodings: [.icc, .unspecifiedMeansSRGB], colorProfiles: [ExportSettings.srgbProfileID], alpha: false,
            lossless: false, lossy: true, metadataContainers: ["exif", "xmp"], writesOrientationBox: false,
            maximumEffortAtFullResolution: nil, sinks: [.dataConsumer], metadataPolicies: Set(ExportMetadataPolicy.allCases),
            colorSpaces: Set(ExportFormat.avif.colorSpaces(bitDepth: 10))
        )
    }

    public func validate(_ settings: ExportSettings) throws(PhotoError) {
        guard settings.format == .avif else { throw PhotoError(.unsupportedOperation, safeDiagnostic: "the AVIF encoder got \(settings.format.rawValue)") }
        try settings.validate()
    }

    /// ADR-128: an odd output edge is refused with the stated reason, permanently (another attempt
    /// would make the same size). Never resized, cropped or padded to fit.
    public static func refuseOddEdges(width: Int, height: Int) throws(PhotoError) {
        if let refusal = ExportFormat.avif.outputSizeRefusal(OutputPixelSize(width: width, height: height)) {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: refusal.message)
        }
    }

    /// The quality ImageIO receives: the settings' percent, capped below 1.0.
    static func encodedQuality(_ settings: ExportSettings) -> Double {
        min(maximumQuality, max(0, settings.imageIOQuality ?? 0.9))
    }

    public func estimate(width: Int, height: Int, settings: ExportSettings) -> (outputBytes: Int64, residentBytes: Int) {
        // Q17: + 0.11–0.34 GiB for 32 MP (≤ 11.3 B/px), plus the encoded bytes held in memory.
        let output = ExportItemDescriptor.outputEstimateBytes(width: width, height: height, settings: settings)
        return (output, width * height * 12 + Int(output))
    }

    public func encode(
        _ raster: OutputRaster, metadata: OutputMetadata, settings: ExportSettings, sink: EncoderSink, isCancelled: @Sendable () -> Bool
    ) throws -> EncodedFacts {
        try validate(settings)
        try Self.refuseOddEdges(width: raster.width, height: raster.height)
        try ImageIOEncoding.checkInputs(raster, settings: settings, isCancelled: isCancelled)
        let start = MetalRenderContext.now()
        let image = try ImageIOEncoding.makeImage(raster)
        let quality = Self.encodedQuality(settings)
        guard quality < 1.0 else {
            throw PhotoError(.invalidInput, safeDiagnostic: "AVIF quality 1.0 is never written (ADR-038)")
        }
        let properties = ImageIOEncoding.destinationProperties(metadata, quality: quality, ppi: settings.resize.ppi)
        try withExtendedLifetime(raster) {
            try ImageIOEncoding.writeThroughMemory(image, typeIdentifier: "public.avif", properties: properties, sink: sink,
                                                   reserveBytes: raster.byteCount + (1 << 20), xmp: try OutputXMP.checkedImageIOXMP(metadata))
        }
        let unspecified = raster.colorEncoding == .srgb
        return EncodedFacts(encoderIdentity: identity, chromaSubsampling: "4:2:0", milliseconds: ImageIOEncoding.milliseconds(since: start),
                            writtenFields: metadata.presentFieldNames, colorTag: unspecified ? Self.unspecifiedSRGBTag : "icc",
                            embeddedICCSHA256: unspecified ? nil : OutputColorSpaces.iccSHA256Hex(raster.colorEncoding))
    }
}
