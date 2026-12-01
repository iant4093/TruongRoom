import Foundation
import PhotoCatalog
import PhotoContracts
import PhotoDomain
import PhotoParsers
import Testing

/// The production mask codec adapter (ADR-042): what the artifact store calls before
/// promotion and on every read. Corrupt bytes are `integrityFailure`; nothing is substituted.
@Suite("S05 PEALPHA artifact codec")
struct S05PEALPHACodecTests {
    static func manifest(_ width: Int, _ height: Int) -> PEALPHAManifest {
        PEALPHAManifest(
            coverageWidth: width, coverageHeight: height, sourceAssetID: AssetID().description, sourceWidth: width * 4,
            sourceHeight: height * 4, producerID: "test.synthetic", producerVersion: "1", dependencyHash: String(repeating: "1", count: 64),
            selectedInstances: [0], coverageToOrientedSource: PEALPHAManifest.scale(coverageWidth: width, coverageHeight: height,
                                                                                     sourceWidth: width * 4, sourceHeight: height * 4),
            normalization: .clampUnitV1
        )
    }

    @Test("Identity, encode → validate → decode, and typed refusals")
    func codec() throws {
        let codec = PEALPHAArtifactCodec()
        #expect(codec.formatID == "pealpha" && codec.formatVersion == 1)
        var values: [Float] = [0.25, -0.42, 1.27, .nan, -0.0, 1]
        CoverageNormalization.clampUnitV1.apply(to: &values)
        let manifest = Self.manifest(3, 2)
        let data = try codec.encode(values, width: 3, height: 2, manifest: manifest)
        try codec.validate(data)
        #expect(try codec.decode(data).values.map(\.bitPattern) == values.map(\.bitPattern))

        var corrupt = data
        corrupt[corrupt.count - 1] ^= 0x01
        do {
            try codec.validate(corrupt)
            Issue.record("corrupt PEALPHA bytes validated")
        } catch let error as PhotoError {
            #expect(error.code == .integrityFailure)
        }
        do {
            _ = try codec.decode(corrupt)
            Issue.record("corrupt PEALPHA bytes decoded")
        } catch {
            #expect(error.code == .integrityFailure)
        }
        // Un-normalized producer output is refused before anything is staged.
        do {
            _ = try codec.encode([1.27], width: 1, height: 1, manifest: Self.manifest(1, 1))
            Issue.record("out-of-range coverage encoded")
        } catch {
            #expect(error.code == .invalidInput)
        }
    }
}
