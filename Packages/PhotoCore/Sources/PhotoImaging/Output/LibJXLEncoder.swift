import CoreGraphics
import Foundation
import PhotoContracts
import PhotoDomain
#if canImport(CJXL)
import CJXL
#endif

/// JPEG XL through the pinned static libjxl 0.12.0 (ADR-038 item 3; pins in document 25, built by
/// `Scripts/build-codecs.sh` into the `CJXL` binary target). This file and `LibJXLHeaderReader`
/// are the only importers of the libjxl module (`Scripts/verify-dependencies.sh`).
///
/// - **Effort 1…7, default 7; 8 and 9 are refused by `validate` at every size** (effort 9 measured
///   141 s and 8.6 GiB on 32 MP, Q17), before libjxl is ever called;
/// - **quality 0…100 → `JxlEncoderDistanceFromQuality`** (quality 90 is distance 1.0, byte-identical
///   in Q17), or **lossless** (`JxlEncoderSetFrameLossless`, `uses_original_profile`; bit-exact in Q17);
/// - **8- or 16-bit input**, 3 channels, no alpha, orientation 1 (pixels are upright);
/// - **color**: enumerated sRGB; Display P3 = P3 primaries + sRGB curve; Rec. 2020 = BT.2100
///   primaries + **sRGB curve** (macOS 27 ImageIO decodes the BT.709 variant about 15/255 too bright);
///   an ICC profile for Adobe RGB (1998) and ProPhoto RGB;
/// - **metadata**: an `Exif` box (4-byte offset 0, then our bounded TIFF stream) and an `xml ` box
///   (XMP), both **uncompressed** (never `brob`), per the policy;
/// - **output**: streamed with `JxlEncoderProcessOutput` through a 1 MiB buffer into the sink;
/// - **threads**: libjxl's own runner with a capped worker count, recorded per item (V166).
///
/// The encode is one noninterruptible native call (≈2.5 s lossy, ≈13.5 s lossless 16-bit at 32 MP,
/// Q17); cancel is checked only before it starts.
///
/// **A build without the framework** (no `ThirdParty/libjxl.xcframework`, so no `CJXL` module)
/// still compiles: `isLinked` is false, the registry leaves JPEG XL out of the encodable formats
/// and reports ``unavailableReason``, and the Export panel shows the format disabled with that text.
public struct LibJXLEncoder: ImageEncoder {
    /// Shown wherever JPEG XL would be chosen in a build without the encoder.
    public static let unavailableReason = "The JPEG XL encoder is not installed in this build."
    /// The worker-thread cap (the four performance cores of the baseline M2; M21-2 measures 2, 4 and
    /// libjxl's default against Develop's slider latency and may lower it).
    public static let maximumWorkerThreads = 4
    public static let outputChunkBytes = 1 << 20

    /// True when this build links libjxl.
    public static var isLinked: Bool {
        #if canImport(CJXL)
        return true
        #else
        return false
        #endif
    }

    /// "0.12.0" from the linked library, or nil.
    public static var libraryVersion: String? {
        #if canImport(CJXL)
        let version = Int(JxlEncoderVersion())
        return "\(version / 1_000_000).\(version / 1000 % 1000).\(version % 1000)"
        #else
        return nil
        #endif
    }

    /// libjxl's Butteraugli distance for a quality percent (`JxlEncoderDistanceFromQuality`: 90 → 1.0,
    /// 100 → 0), or nil in a build without the library.
    public static func distance(forQualityPercent quality: Int) -> Float? {
        #if canImport(CJXL)
        return JxlEncoderDistanceFromQuality(Float(quality))
        #else
        return nil
        #endif
    }

    public static var workerThreads: Int {
        max(1, min(maximumWorkerThreads, ProcessInfo.processInfo.activeProcessorCount))
    }

    /// Worker threads for this encoder; nil uses ``workerThreads`` (the capped default). Measurement
    /// M21-2 passes 2, 4 and 0 (libjxl's own default); the app always uses the default.
    public let threadOverride: Int?

    public init(workerThreads: Int? = nil) {
        threadOverride = workerThreads
    }

    public var formatID: String { ExportFormat.jxl.rawValue }
    public var identity: String { "libjxl/\(Self.libraryVersion ?? "not-installed")" }

    public var capabilities: EncoderCapabilities {
        EncoderCapabilities(
            bitDepths: [8, 16], colorEncodings: [.enumerated, .icc], colorProfiles: [ExportSettings.srgbProfileID], alpha: false,
            lossless: true, lossy: true, metadataContainers: ["exif", "xmp"], writesOrientationBox: true,
            maximumEffortAtFullResolution: ExportSettings.maximumJXLEffort, sinks: [.dataConsumer],
            metadataPolicies: Set(ExportMetadataPolicy.allCases), colorSpaces: Set(ExportFormat.jxl.colorSpaces(bitDepth: 16))
        )
    }

    /// The settings are judged first (effort 8/9, a missing effort, an unavailable depth or space are
    /// `invalidInput`), so a crafted preset is refused the same way in a build with and without the
    /// encoder; then the missing encoder is `unsupportedOperation`.
    public func validate(_ settings: ExportSettings) throws(PhotoError) {
        guard settings.format == .jxl else { throw PhotoError(.unsupportedOperation, safeDiagnostic: "the JPEG XL encoder got \(settings.format.rawValue)") }
        try settings.validate()
        guard Self.isLinked else { throw PhotoError(.unsupportedOperation, safeDiagnostic: Self.unavailableReason) }
    }

    public func estimate(width: Int, height: Int, settings: ExportSettings) -> (outputBytes: Int64, residentBytes: Int) {
        // Q17: effort 7 lossy + 0.5 GiB for 32 MP (≈ 16.6 B/px). Lossless is a seed until M21-1.
        let output = ExportItemDescriptor.outputEstimateBytes(width: width, height: height, settings: settings)
        let perPixel = settings.lossless ? (settings.bitDepth > 8 ? 24 : 12) : 18
        return (output, width * height * perPixel)
    }

    /// How the file declares its color (recorded in provenance).
    static func colorTag(_ encoding: OutputColorEncoding) -> String {
        switch encoding {
        case .srgb: "jxl-enum srgb/srgb"
        case .displayP3: "jxl-enum p3/srgb"
        case .rec2020SRGB: "jxl-enum bt2100/srgb"
        case .rec2020BT709, .adobeRGB1998, .prophoto: "jxl-icc"
        }
    }

    public func encode(
        _ raster: OutputRaster, metadata: OutputMetadata, settings: ExportSettings, sink: EncoderSink, isCancelled: @Sendable () -> Bool
    ) throws -> EncodedFacts {
        try validate(settings)
        try ImageIOEncoding.checkInputs(raster, settings: settings, isCancelled: isCancelled)
        guard raster.colorEncoding != .rec2020BT709 else {
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "JPEG XL Rec. 2020 uses the sRGB transfer curve (ADR-038)")
        }
        guard case .consumer(let byteSink) = sink else {
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "the JPEG XL encoder streams to a byte consumer")
        }
        guard let effort = settings.effort, (1...ExportSettings.maximumJXLEffort).contains(effort) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "export settings field effort: JPEG XL effort is limited to 1…7")
        }
        #if canImport(CJXL)
        let start = MetalRenderContext.now()
        let exif = try Self.exifBox(metadata, width: raster.width, height: raster.height, ppi: settings.resize.ppi)
        let xmp = try OutputXMP.checkedPacket(metadata)
        let requested = threadOverride ?? Self.workerThreads
        let threads = requested > 0 ? requested : Int(JxlThreadParallelRunnerDefaultNumWorkerThreads())
        try Self.run(raster: raster, settings: settings, effort: effort, exif: exif, xmp: xmp, threads: threads, sink: byteSink)
        let usesICC = Self.colorTag(raster.colorEncoding) == "jxl-icc"
        return EncodedFacts(
            encoderIdentity: identity, chromaSubsampling: nil, milliseconds: ImageIOEncoding.milliseconds(since: start),
            writtenFields: metadata.presentFieldNames, colorTag: Self.colorTag(raster.colorEncoding),
            embeddedICCSHA256: usesICC ? OutputColorSpaces.iccSHA256Hex(raster.colorEncoding) : nil, effort: effort, workerThreads: threads
        )
        #else
        _ = (byteSink, effort)
        throw PhotoError(.unsupportedOperation, safeDiagnostic: Self.unavailableReason)
        #endif
    }

    /// The `Exif` box payload: a 4-byte big-endian offset to the TIFF header (0), then the stream.
    static func exifBox(_ metadata: OutputMetadata, width: Int, height: Int, ppi: Int? = nil) throws(PhotoError) -> Data {
        var box = Data([0, 0, 0, 0])
        box.append(try ExifTIFFWriter.encode(metadata, pixelWidth: width, pixelHeight: height, ppi: ppi))
        return box
    }

    #if canImport(CJXL)
    private static func failure(_ step: String, _ encoder: OpaquePointer?) -> PhotoError {
        let code = encoder.map { Int(JxlEncoderGetError($0).rawValue) } ?? -1
        return PhotoError(.ioFailure, safeDiagnostic: "libjxl \(step) failed (error \(code))")
    }

    /// One whole encode: create, describe, add the boxes and the frame, then stream the output.
    private static func run(
        raster: OutputRaster, settings: ExportSettings, effort: Int, exif: Data, xmp: Data?, threads: Int, sink: any OutputByteSink
    ) throws {
        guard let encoder = JxlEncoderCreate(nil) else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "libjxl could not create an encoder")
        }
        defer { JxlEncoderDestroy(encoder) }
        guard let runner = JxlThreadParallelRunnerCreate(nil, threads) else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "libjxl could not create its thread runner")
        }
        defer { JxlThreadParallelRunnerDestroy(runner) }
        guard JxlEncoderSetParallelRunner(encoder, JxlThreadParallelRunner, runner) == JXL_ENC_SUCCESS else {
            throw failure("set runner", encoder)
        }

        var info = JxlBasicInfo()
        JxlEncoderInitBasicInfo(&info)
        info.xsize = UInt32(raster.width)
        info.ysize = UInt32(raster.height)
        info.bits_per_sample = UInt32(raster.bitsPerSample)
        info.exponent_bits_per_sample = 0
        info.num_color_channels = 3
        info.num_extra_channels = 0
        info.alpha_bits = 0
        info.uses_original_profile = settings.lossless ? JXL_TRUE : JXL_FALSE
        info.orientation = JXL_ORIENT_IDENTITY
        guard JxlEncoderUseBoxes(encoder) == JXL_ENC_SUCCESS else { throw failure("use boxes", encoder) }
        guard JxlEncoderSetBasicInfo(encoder, &info) == JXL_ENC_SUCCESS else { throw failure("basic info", encoder) }

        // Color: enumerated where JPEG XL has the space, an ICC profile otherwise.
        var color = JxlColorEncoding()
        color.color_space = JXL_COLOR_SPACE_RGB
        color.white_point = JXL_WHITE_POINT_D65
        color.rendering_intent = JXL_RENDERING_INTENT_PERCEPTUAL
        color.transfer_function = JXL_TRANSFER_FUNCTION_SRGB
        var enumerated = true
        switch raster.colorEncoding {
        case .srgb: color.primaries = JXL_PRIMARIES_SRGB
        case .displayP3: color.primaries = JXL_PRIMARIES_P3
        case .rec2020SRGB: color.primaries = JXL_PRIMARIES_2100
        case .rec2020BT709, .adobeRGB1998, .prophoto: enumerated = false
        }
        if enumerated {
            guard JxlEncoderSetColorEncoding(encoder, &color) == JXL_ENC_SUCCESS else { throw failure("color encoding", encoder) }
        } else {
            guard let icc = OutputColorSpaces.iccData(raster.colorEncoding) else {
                throw PhotoError(.resourceUnavailable, safeDiagnostic: "the \(raster.colorEncoding.rawValue) ICC profile is unavailable")
            }
            let status = icc.withUnsafeBytes { bytes in
                JxlEncoderSetICCProfile(encoder, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
            }
            guard status == JXL_ENC_SUCCESS else { throw failure("ICC profile", encoder) }
        }

        // Metadata boxes, uncompressed (compress_box = false: never `brob`).
        let exifStatus = exif.withUnsafeBytes { bytes in
            JxlEncoderAddBox(encoder, "Exif", bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, JXL_FALSE)
        }
        guard exifStatus == JXL_ENC_SUCCESS else { throw failure("Exif box", encoder) }
        if let xmp {
            let xmpStatus = xmp.withUnsafeBytes { bytes in
                JxlEncoderAddBox(encoder, "xml ", bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, JXL_FALSE)
            }
            guard xmpStatus == JXL_ENC_SUCCESS else { throw failure("xml box", encoder) }
        }
        JxlEncoderCloseBoxes(encoder)

        guard let frame = JxlEncoderFrameSettingsCreate(encoder, nil) else { throw failure("frame settings", encoder) }
        guard JxlEncoderFrameSettingsSetOption(frame, JXL_ENC_FRAME_SETTING_EFFORT, Int64(effort)) == JXL_ENC_SUCCESS else {
            throw failure("effort", encoder)
        }
        if settings.lossless {
            guard JxlEncoderSetFrameLossless(frame, JXL_TRUE) == JXL_ENC_SUCCESS else { throw failure("lossless", encoder) }
        } else {
            let distance = JxlEncoderDistanceFromQuality(Float(settings.qualityPercent ?? ExportSettings.defaultQualityPercent))
            // Distance 0 would be mathematically lossless: a lossy output never asks for it (lossless is its own mode).
            guard JxlEncoderSetFrameDistance(frame, max(distance, 0.01)) == JXL_ENC_SUCCESS else { throw failure("distance", encoder) }
        }
        var format = JxlPixelFormat(
            num_channels: 3, data_type: raster.bitsPerSample == 16 ? JXL_TYPE_UINT16 : JXL_TYPE_UINT8, endianness: JXL_NATIVE_ENDIAN, align: 0
        )
        let added = withExtendedLifetime(raster) {
            JxlEncoderAddImageFrame(frame, &format, UnsafeRawPointer(raster.bytes.baseAddress), raster.byteCount)
        }
        guard added == JXL_ENC_SUCCESS else { throw failure("add frame", encoder) }
        JxlEncoderCloseInput(encoder)

        // Streamed output: libjxl fills the buffer, the sink gets what was produced.
        var buffer = [UInt8](repeating: 0, count: outputChunkBytes)
        while true {
            let (status, produced): (JxlEncoderStatus, Int) = buffer.withUnsafeMutableBufferPointer { pointer in
                var next = pointer.baseAddress
                var available = pointer.count
                let status = JxlEncoderProcessOutput(encoder, &next, &available)
                return (status, pointer.count - available)
            }
            if produced > 0 {
                let written = buffer.withUnsafeBytes { sink.write(UnsafeRawBufferPointer(rebasing: $0[0..<produced])) }
                guard written else { throw sink.firstError ?? PhotoError(.ioFailure, safeDiagnostic: "the JPEG XL output could not be written") }
            }
            if status == JXL_ENC_NEED_MORE_OUTPUT { continue }
            guard status == JXL_ENC_SUCCESS else { throw failure("process output", encoder) }
            break
        }
    }
    #endif
}

/// Reads a JPEG XL file's header with libjxl's decoder (basic info and color encoding only; no
/// pixels) for the in-process output check: bits per sample, orientation, and whether the color is
/// an enumerated encoding or an ICC profile. Without the library it returns nil, and no JPEG XL
/// can have been written either.
enum LibJXLHeaderReader {
    static func containerFacts(_ prefix: Data) -> ImageIOOutputInspector.ContainerFacts? {
        #if canImport(CJXL)
        guard !prefix.isEmpty, let decoder = JxlDecoderCreate(nil) else { return nil }
        defer { JxlDecoderDestroy(decoder) }
        let events = Int32(JXL_DEC_BASIC_INFO.rawValue | JXL_DEC_COLOR_ENCODING.rawValue)
        guard JxlDecoderSubscribeEvents(decoder, events) == JXL_DEC_SUCCESS else { return nil }
        return prefix.withUnsafeBytes { bytes -> ImageIOOutputInspector.ContainerFacts? in
            guard let base = bytes.bindMemory(to: UInt8.self).baseAddress,
                  JxlDecoderSetInput(decoder, base, bytes.count) == JXL_DEC_SUCCESS
            else { return nil }
            var info = JxlBasicInfo()
            var haveInfo = false
            var color: String?
            var hasICC = false
            for _ in 0..<16 {
                let status = JxlDecoderProcessInput(decoder)
                if status == JXL_DEC_BASIC_INFO {
                    haveInfo = JxlDecoderGetBasicInfo(decoder, &info) == JXL_DEC_SUCCESS
                } else if status == JXL_DEC_COLOR_ENCODING {
                    var encoding = JxlColorEncoding()
                    if JxlDecoderGetColorAsEncodedProfile(decoder, JXL_COLOR_PROFILE_TARGET_ORIGINAL, &encoding) == JXL_DEC_SUCCESS {
                        color = "jxl-enum \(primariesName(encoding.primaries))/\(transferName(encoding.transfer_function))"
                    } else {
                        var size = 0
                        if JxlDecoderGetICCProfileSize(decoder, JXL_COLOR_PROFILE_TARGET_ORIGINAL, &size) == JXL_DEC_SUCCESS, size > 0 {
                            color = "jxl-icc"
                            hasICC = true
                        }
                    }
                    break
                } else {
                    break // success, an error, or more input than the prefix holds
                }
            }
            guard haveInfo, info.num_color_channels == 3, info.alpha_bits == 0 else { return nil }
            let rotation = info.orientation == JXL_ORIENT_IDENTITY ? 0 : 1
            return ImageIOOutputInspector.ContainerFacts(
                bitDepth: Int(info.bits_per_sample), chroma: nil, color: color, hasICC: hasICC, colorSpecified: color != nil, rotation: rotation
            )
        }
        #else
        _ = prefix
        return nil
        #endif
    }

    #if canImport(CJXL)
    static func primariesName(_ primaries: JxlPrimaries) -> String {
        if primaries == JXL_PRIMARIES_SRGB { return "srgb" }
        if primaries == JXL_PRIMARIES_P3 { return "p3" }
        if primaries == JXL_PRIMARIES_2100 { return "bt2100" }
        return "custom"
    }

    static func transferName(_ transfer: JxlTransferFunction) -> String {
        if transfer == JXL_TRANSFER_FUNCTION_SRGB { return "srgb" }
        if transfer == JXL_TRANSFER_FUNCTION_709 { return "bt709" }
        if transfer == JXL_TRANSFER_FUNCTION_LINEAR { return "linear" }
        if transfer == JXL_TRANSFER_FUNCTION_GAMMA { return "gamma" }
        return "other"
    }
    #endif
}
