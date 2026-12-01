import Foundation
import PhotoContracts
import PhotoDomain
import PhotoParsers

/// S23c: validation of the Lightroom media the import keeps (ADR-054.2), over PhotoParsers' bounded
/// readers. A rejection is `invalidInput` for bytes about to be stored, and `integrityFailure` for
/// stored bytes that no longer validate (the artifact store re-validates on read).
public struct LightroomMediaValidator: LightroomMediaValidating {
    public init() {}

    public var previewCodec: any ArtifactFormatCodec { LightroomPreviewCodec() }
    public var smartPreviewCodec: any ArtifactFormatCodec { LightroomSmartPreviewCodec() }

    public func previewFacts(_ bytes: Data, expectedLongEdge: Int?) throws -> LightroomMediaFacts {
        do {
            let facts = try LightroomPreviewFile.validate([UInt8](bytes), expectedLongEdge: expectedLongEdge)
            return LightroomMediaFacts(width: facts.width, height: facts.height, encoding: facts.encoding)
        } catch {
            throw PhotoError(.invalidInput, safeDiagnostic: "a Lightroom preview is not a usable JPEG (\(error.kind.rawValue): \(error.reason))")
        }
    }

    public func smartPreviewFacts(_ bytes: Data) throws -> LightroomMediaFacts {
        do {
            let facts = try SmartPreviewDNG.validate([UInt8](bytes), maximumLongEdge: LightroomMediaFormats.maximumSmartPreviewLongEdge)
            return LightroomMediaFacts(width: facts.width, height: facts.height, encoding: facts.encoding)
        } catch {
            throw PhotoError(.invalidInput, safeDiagnostic: "a Smart Preview is not a usable DNG (\(error.kind.rawValue): \(error.reason))")
        }
    }
}

/// `lr-preview-jpeg` v1: one Lightroom preview level, a whole plain JPEG ≤ 4 MiB.
public struct LightroomPreviewCodec: ArtifactFormatCodec {
    public init() {}
    public var formatID: String { LightroomMediaFormats.previewFormatID }
    public var formatVersion: UInt32 { LightroomMediaFormats.formatVersion }

    public func validate(_ bytes: Data) throws {
        do {
            _ = try LightroomPreviewFile.validate([UInt8](bytes))
        } catch {
            throw PhotoError(.integrityFailure, safeDiagnostic: "stored Lightroom preview does not validate (\(error.kind.rawValue))")
        }
    }
}

/// `lr-smart-preview-dng` v1: one Smart Preview, a DNG whose main image is ≤ 2560 px, ≤ 32 MiB.
public struct LightroomSmartPreviewCodec: ArtifactFormatCodec {
    public init() {}
    public var formatID: String { LightroomMediaFormats.smartPreviewFormatID }
    public var formatVersion: UInt32 { LightroomMediaFormats.formatVersion }

    public func validate(_ bytes: Data) throws {
        do {
            _ = try SmartPreviewDNG.validate([UInt8](bytes), maximumLongEdge: LightroomMediaFormats.maximumSmartPreviewLongEdge)
        } catch {
            throw PhotoError(.integrityFailure, safeDiagnostic: "stored Smart Preview does not validate (\(error.kind.rawValue))")
        }
    }
}
