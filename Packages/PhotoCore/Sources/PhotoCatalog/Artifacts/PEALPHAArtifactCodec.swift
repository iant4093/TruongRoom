import Foundation
import PhotoContracts
import PhotoDomain
import PhotoParsers

/// The production mask container codec for the artifact store (ADR-042: PEALPHA v1 per
/// document 30). `validate` runs the full bounded check (header, manifest, every index entry,
/// every tile's inflation, SHA-256 and values) with one tile scratch buffer and no output
/// image. Every rejection is `integrityFailure`; nothing is ever substituted. Authoritative
/// masks are never read through ImageIO.
public struct PEALPHAArtifactCodec: ArtifactFormatCodec {
    public init() {}

    public var formatID: String { PEALPHAFormat.formatID }
    public var formatVersion: UInt32 { UInt32(PEALPHAFormat.containerVersion) }

    public func validate(_ bytes: Data) throws {
        var failure: ParseFailure?
        bytes.withUnsafeBytes { raw in
            do {
                _ = try PEALPHAReader.verify(raw)
            } catch {
                failure = (error as Any) as? ParseFailure ?? ParseFailure(.malformed, "PEALPHA verification failed")
            }
        }
        if let failure {
            throw PhotoError(.integrityFailure, safeDiagnostic: "PEALPHA artifact rejected: \(failure)")
        }
    }

    /// Decodes a stored mask (full image) after the store has checked its file hash.
    public func decode(_ bytes: Data) throws(PhotoError) -> PEALPHAReader.Coverage {
        do {
            return try PEALPHAReader.decode([UInt8](bytes))
        } catch {
            let failure = (error as Any) as? ParseFailure
            throw PhotoError(.integrityFailure, safeDiagnostic: "PEALPHA artifact rejected: \(failure?.description ?? "unknown")")
        }
    }

    /// Encodes producer coverage that has already been normalized (see ``CoverageNormalization``).
    /// A writer refusal is `invalidInput`: nothing is staged.
    public func encode(_ values: [Float], width: Int, height: Int, manifest: PEALPHAManifest) throws(PhotoError) -> Data {
        do {
            return Data(try PEALPHAWriter.encode(values, width: width, height: height, manifest: manifest))
        } catch {
            let failure = (error as Any) as? ParseFailure
            throw PhotoError(.invalidInput, safeDiagnostic: "PEALPHA encode refused: \(failure?.description ?? "unknown")")
        }
    }
}
