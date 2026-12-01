import Foundation
import PhotoContracts
import PhotoDomain

/// The encoders of this build, keyed by format (S06 brief section 8; S21a registers PNG, HEIC, AVIF
/// and JPEG XL here without touching job code).
///
/// JPEG, TIFF, PNG, HEIC and AVIF are ImageIO writers and always present. JPEG XL is present only
/// when the build links the pinned libjxl (`Scripts/build-codecs.sh` → the `CJXL` binary target).
/// A build without it still lists JPEG XL in the menu, disabled, with ``unavailableReason(for:)``
/// as its explanation: it is never silently missing, and nothing pretends to encode it.
public struct EncoderRegistry: ImageEncoderRegistry {
    private let encoders: [ExportFormat: any ImageEncoder]
    private let unavailable: [ExportFormat: String]

    /// Every encoder of this build.
    public static var buildEncoders: [any ImageEncoder] {
        var encoders: [any ImageEncoder] = [
            ImageIOJPEGEncoder(), ImageIOTIFFEncoder(), ImageIOPNGEncoder(), ImageIOHEICEncoder(), ImageIOAVIFEncoder(),
        ]
        if LibJXLEncoder.isLinked { encoders.append(LibJXLEncoder()) }
        return encoders
    }

    /// The reasons of the formats this build cannot encode.
    public static var buildUnavailable: [ExportFormat: String] {
        LibJXLEncoder.isLinked ? [:] : [.jxl: LibJXLEncoder.unavailableReason]
    }

    public init(encoders: [any ImageEncoder] = EncoderRegistry.buildEncoders, unavailable: [ExportFormat: String] = EncoderRegistry.buildUnavailable) {
        var map: [ExportFormat: any ImageEncoder] = [:]
        for encoder in encoders {
            if let format = ExportFormat(rawValue: encoder.formatID) { map[format] = encoder }
        }
        self.encoders = map
        self.unavailable = unavailable
    }

    public var formats: [ExportFormat] { ExportFormat.allCases.filter { encoders[$0] != nil } }

    public func encoder(for format: ExportFormat) throws(PhotoError) -> any ImageEncoder {
        guard let encoder = encoders[format] else {
            throw PhotoError(.unsupportedOperation, safeDiagnostic: unavailableReason(for: format) ?? "no encoder for \(format.rawValue) in this build")
        }
        return encoder
    }

    public func unavailableReason(for format: ExportFormat) -> String? {
        if encoders[format] != nil { return nil }
        return unavailable[format] ?? "The \(format.title) encoder is not installed in this build."
    }
}
