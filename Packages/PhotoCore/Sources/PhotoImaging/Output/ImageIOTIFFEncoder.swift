import CoreGraphics
import Foundation
import ImageIO
import PhotoContracts
import PhotoDomain

/// Integer RGB TIFF through ImageIO (S06's 16-bit encoder generalized; U6-8, ADR-045): 8 or 16
/// bits per sample, SamplesPerPixel 3, no ExtraSamples, Photometric RGB, PlanarConfiguration 1,
/// SampleFormat uint, the chosen space's ICC profile once (tag 34675), orientation 1.
/// Compression is None, so the size is exactly w × h × 3 × bytes per sample + header; LZW and
/// Deflate stay refused by ``ExportSettings/validate()`` until M21-3 shows ImageIO honors them at
/// both depths (C21-14). The 16-bit sRGB path is S06's, byte for byte (T21-1).
public struct ImageIOTIFFEncoder: ImageEncoder {
    public init() {}

    public var formatID: String { ExportFormat.tiff.rawValue }
    public var identity: String { "imageio.tiff/\(OSRawIdentity.current)" }

    public var capabilities: EncoderCapabilities {
        EncoderCapabilities(
            bitDepths: [8, 16], colorEncodings: [.icc], colorProfiles: [ExportSettings.srgbProfileID], alpha: false, lossless: true,
            lossy: false, metadataContainers: ["exif", "tiff", "iptc", "xmp"], writesOrientationBox: true, maximumEffortAtFullResolution: nil,
            sinks: [.dataConsumer, .temporaryURL], metadataPolicies: Set(ExportMetadataPolicy.allCases),
            colorSpaces: Set(ExportFormat.tiff.colorSpaces(bitDepth: 16))
        )
    }

    /// TIFF Compression tag values (TIFF 6.0; 8 is Adobe Deflate).
    static func compressionTag(_ compression: ExportTIFFCompression) -> Int {
        switch compression {
        case .none: 1
        case .lzw: 5
        case .deflate: 8
        }
    }

    public func validate(_ settings: ExportSettings) throws(PhotoError) {
        guard settings.format == .tiff else { throw PhotoError(.unsupportedOperation, safeDiagnostic: "the TIFF encoder got \(settings.format.rawValue)") }
        try settings.validate()
    }

    public func estimate(width: Int, height: Int, settings: ExportSettings) -> (outputBytes: Int64, residentBytes: Int) {
        // ImageIO may buffer the whole uncompressed file for a byte consumer (M2 measures it).
        let output = ExportItemDescriptor.outputEstimateBytes(width: width, height: height, settings: settings)
        return (output, Int(output))
    }

    public func encode(
        _ raster: OutputRaster, metadata: OutputMetadata, settings: ExportSettings, sink: EncoderSink, isCancelled: @Sendable () -> Bool
    ) throws -> EncodedFacts {
        try validate(settings)
        try ImageIOEncoding.checkInputs(raster, settings: settings, isCancelled: isCancelled)
        let start = MetalRenderContext.now()
        let image = try ImageIOEncoding.makeImage(raster)
        let compression = Self.compressionTag(settings.tiffCompression ?? ExportTIFFCompression.none)
        var properties = ImageIOEncoding.destinationProperties(metadata, quality: nil, extraTIFF: [kCGImagePropertyTIFFCompression: compression],
                                                               ppi: settings.resize.ppi)
        // Batch B1-J (ADR-096 item 3), as the JPEG: a TIFF whose XMP holds descriptive values gets no
        // XMP object (ImageIO would derive IIM datasets from it, over their bounds, and writes no
        // packet for an object that holds only a caption or a creator); its IIM comes from the IPTC
        // dictionary alone, which holds only what fits (``IPTCIIM``; a TIFF has no container bound
        // within the export's bounds), and tag 700 is the export's own packet. Every other TIFF is
        // S06's/S21a's call.
        let iim = IPTCIIM.plan(metadata, capacity: nil)
        let packet = try OutputXMP.tiffPacket(metadata)
        if packet != nil {
            properties[kCGImageMetadataShouldExcludeXMP] = true
            properties = IPTCIIM.limiting(properties, to: iim)
        }
        let imageIOXMP = packet == nil ? try OutputXMP.checkedImageIOAdditions(metadata) : nil
        let finish: ((any OutputFileEditing) throws -> Void)? = packet.map { packet in { try IPTCIIM.setTIFFXMP(packet, in: $0) } }
        // The one block the output is written into (S06 review F1): uncompressed and Deflate are the
        // raster plus headers (Deflate falls back to stored blocks); LZW can grow noisy 16-bit data,
        // by at most the 12-bit code per 8-bit byte. 1 MiB covers the header, ICC profile and metadata,
        // and the export's own XMP packet is added to it (it is appended after ImageIO's file).
        let raw = raster.byteCount
        let metadataReserve = (1 << 20) + (packet?.count ?? 0)
        let reserve: Int = switch settings.tiffCompression ?? ExportTIFFCompression.none {
        case .none: raw + metadataReserve
        case .lzw: raw + raw / 2 + metadataReserve
        case .deflate: raw + raw / 64 + metadataReserve
        }
        _ = try withExtendedLifetime(raster) {
            try ImageIOEncoding.write(image, typeIdentifier: "public.tiff", properties: properties, sink: sink,
                                      reserveBytes: reserve, xmp: imageIOXMP, finish: finish)
        }
        return EncodedFacts(encoderIdentity: identity, chromaSubsampling: nil, milliseconds: ImageIOEncoding.milliseconds(since: start),
                            writtenFields: metadata.presentFieldNames, colorTag: "icc",
                            embeddedICCSHA256: OutputColorSpaces.iccSHA256Hex(raster.colorEncoding), iptcNote: iim.note)
    }
}

/// S06's name of the TIFF encoder (its tests and the durability host still use it).
public typealias ImageIOTIFF16Encoder = ImageIOTIFFEncoder
