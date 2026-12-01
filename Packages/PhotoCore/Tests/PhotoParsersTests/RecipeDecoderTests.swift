import Foundation
import PhotoParsers
import Testing

/// T2 (parser half; the write-time gate and the Domain mapping are tested in PhotoCatalog):
/// the strict recipe schema 1 decoder.
@Suite("T2 RecipeDecoder")
struct RecipeDecoderTests {
    static let asset = "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0"

    /// The S03 baseline encoding (sorted keys, no spaces) for `asset`.
    static func recipe(
        operations: String = "[]", provider: String = #"{"decoderSelection":"providerDefault","kind":"cameraRaw"}"#,
        artifacts: String = "[]", maskRoots: String = "[]", profiles: String = "[]", schema: String = "1", graph: String = "1",
        asset: String = asset, extra: String = ""
    ) -> [UInt8] {
        Array((#"{"acceptedArtifacts":\#(artifacts),"graphVersion":\#(graph),"maskRoots":\#(maskRoots),"operations":\#(operations),"#
            + #""profileDependencies":\#(profiles),"providerConfig":\#(provider),"schemaVersion":\#(schema),"sourceAssetID":"\#(asset)"\#(extra)}"#).utf8)
    }

    func failure(_ bytes: [UInt8], expected: String? = asset) -> ParseFailure? {
        do {
            _ = try RecipeDecoder.decode(bytes, expectedAssetID: expected)
            return nil
        } catch {
            return (error as Any) as? ParseFailure
        }
    }

    @Test("The S03 baseline decodes as providerDefault with no operations")
    func baseline() throws {
        let parsed = try RecipeDecoder.decode(Self.recipe(), expectedAssetID: Self.asset)
        #expect(parsed.schemaVersion == 1 && parsed.graphVersion == 1)
        #expect(parsed.providerConfig == .providerDefault(kind: "cameraRaw"))
        #expect(parsed.operations.isEmpty && parsed.acceptedArtifacts.isEmpty)
        #expect(parsed.sourceAssetID == Self.asset)
    }

    @Test("Exposure v1 with a pinned decoder; exact hundredths only, never 0, within ±5")
    func exposure() throws {
        let pinned = #"{"decoderSelection":"pinned","decoderVersion":"9","kind":"cameraRaw","providerID":"apple.cirawfilter"}"#
        for (text, hundredths) in [("0.29", 29), ("-1.5", -150), ("5", 500), ("-5", -500), ("0.01", 1), ("2.37", 237)] {
            let parsed = try RecipeDecoder.decode(
                Self.recipe(operations: #"[{"id":"exposure","params":{"ev":\#(text)},"version":1}]"#, provider: pinned)
            )
            #expect(parsed.operations == [.exposure(hundredths: hundredths)], "\(text)")
            #expect(parsed.providerConfig == .pinned(kind: "cameraRaw", providerID: "apple.cirawfilter", decoderVersion: "9"))
        }
        for text in ["0", "0.001", "5.01", "-5.5", "0.375", "1e-2", "0.29000000000000004"] {
            let bytes = Self.recipe(operations: #"[{"id":"exposure","params":{"ev":\#(text)},"version":1}]"#)
            if text == "1e-2" {
                // 1e-2 is the binary64 nearest to 0.01: the value is exact even though the
                // spelling differs (the writer's re-encode gate rejects that spelling).
                #expect(failure(bytes) == nil, "\(text)")
            } else {
                #expect(failure(bytes)?.kind == .malformed, "\(text)")
            }
        }
        let twice = #"[{"id":"exposure","params":{"ev":1},"version":1},{"id":"exposure","params":{"ev":2},"version":1}]"#
        #expect(failure(Self.recipe(operations: twice))?.reason == "exposure appears twice")
    }

    @Test("Unknown operations, versions, selections, schema and graph versions are unsupported")
    func unsupported() {
        #expect(failure(Self.recipe(operations: #"[{"id":"contrast","params":{},"version":1}]"#))?.kind == .unsupported)
        #expect(failure(Self.recipe(operations: #"[{"id":"exposure","params":{"ev":1},"version":2}]"#))?.kind == .unsupported)
        #expect(failure(Self.recipe(provider: #"{"decoderSelection":"latest","kind":"cameraRaw"}"#))?.kind == .unsupported)
        #expect(failure(Self.recipe(provider: #"{"decoderSelection":"providerDefault","kind":"jpeg"}"#))?.kind == .unsupported)
        #expect(failure(Self.recipe(schema: "2"))?.kind == .unsupported)
        // Graph 2 (S09) and graph 3 (G3) are supported (S09RecipeDecoderTests, G3RecipeDecoderTests);
        // the next one is not.
        #expect(failure(Self.recipe(graph: "4"))?.kind == .unsupported)
        #expect(failure(Self.recipe(maskRoots: #"["ab"]"#))?.reason == "mask graphs need a newer build")
        #expect(failure(Self.recipe(profiles: #"[{"x":1}]"#))?.kind == .unsupported)
    }

    @Test("A closed key set: missing, extra and mistyped keys are malformed")
    func closedKeys() {
        #expect(failure(Self.recipe(extra: #","x":1"#))?.kind == .malformed)
        #expect(failure(Array(#"{"schemaVersion":1}"#.utf8))?.kind == .malformed)
        #expect(failure(Self.recipe(schema: "\"1\""))?.kind == .malformed)
        #expect(failure(Self.recipe(schema: "1.0"))?.kind == .malformed)
        #expect(failure(Self.recipe(schema: "0"))?.kind == .malformed)
        #expect(failure(Self.recipe(provider: #"{"decoderSelection":"providerDefault","kind":"cameraRaw","decoderVersion":"9"}"#))?.kind == .malformed)
        #expect(failure(Self.recipe(provider: #"{"decoderSelection":"pinned","kind":"cameraRaw"}"#))?.kind == .malformed)
        #expect(failure(Self.recipe(operations: #"[{"id":"exposure","params":{"ev":1,"x":2},"version":1}]"#))?.kind == .malformed)
        #expect(failure(Array("[]".utf8))?.kind == .malformed)
    }

    @Test("sourceAssetID must be lowercase and equal the owning asset")
    func owner() {
        #expect(failure(Self.recipe(), expected: "11111111-2222-3333-4444-555555555555")?.kind == .integrity)
        #expect(failure(Self.recipe(asset: Self.asset.uppercased()))?.kind == .malformed)
        #expect(failure(Self.recipe(asset: "not-a-uuid"))?.kind == .malformed)
        #expect(failure(Self.recipe(), expected: nil) == nil)
    }

    @Test("Accepted artifact references: lowercase hash, tokens, no duplicates")
    func artifacts() throws {
        let hash = String(repeating: "ab", count: 32)
        let one = #"[{"formatID":"test.f32","formatVersion":1,"hash":"\#(hash)","role":"mask"}]"#
        let parsed = try RecipeDecoder.decode(Self.recipe(artifacts: one))
        #expect(parsed.acceptedArtifacts == [ParsedArtifactReference(hashHex: hash, role: "mask", formatID: "test.f32", formatVersion: 1)])
        let duplicate = #"[{"formatID":"a","formatVersion":1,"hash":"\#(hash)","role":"mask"},{"formatID":"b","formatVersion":1,"hash":"\#(hash)","role":"mask"}]"#
        #expect(failure(Self.recipe(artifacts: duplicate))?.reason == "duplicate artifact reference")
        let upper = #"[{"formatID":"a","formatVersion":1,"hash":"\#(hash.uppercased())","role":"mask"}]"#
        #expect(failure(Self.recipe(artifacts: upper))?.kind == .malformed)
        let spaced = #"[{"formatID":"a b","formatVersion":1,"hash":"\#(hash)","role":"mask"}]"#
        #expect(failure(Self.recipe(artifacts: spaced))?.kind == .malformed)
    }

    @Test("Duplicate keys anywhere in a recipe are rejected (Foundation's decoders accept them)")
    func duplicateKeys() {
        let bytes = Array((String(decoding: Self.recipe(), as: UTF8.self).dropLast() + #","schemaVersion":1}"#).utf8)
        #expect(failure(bytes)?.reason == "duplicate object key")
    }
}
