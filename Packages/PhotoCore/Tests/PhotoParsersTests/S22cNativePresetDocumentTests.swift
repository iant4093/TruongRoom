import Foundation
import PhotoParsers
import Testing

/// S22c: the native preset document (the stored form of presets made in TruongRoom). Strict
/// grammar, canonical writer, committed seeds, and the macOS half of its fuzzing: 10,000 seeded
/// mutations, each ending in a document that round-trips or in a typed ParseFailure. The Linux
/// half is `FuzzNativePresetDocument`.
@Suite("S22c native preset document", .serialized)
struct S22cNativePresetDocumentTests {
    static let uuid = "0123456789ABCDEF0123456789ABCDEF"
    static let version = "20000000-0000-4000-8000-000000000001"

    static func document(_ settings: [NativePresetSetting]) throws -> NativePresetDocument {
        try NativePresetDocument(presetUUID: uuid, versionID: version, settings: settings)
    }

    static func failure(_ bytes: [UInt8]) -> ParseFailure? {
        do {
            _ = try NativePresetDocumentParser.parse(bytes)
            return nil
        } catch let failure as ParseFailure {
            return failure
        } catch {
            return ParseFailure(.malformed, "untyped")
        }
    }

    static func seeds() -> [[UInt8]] {
        XMPMutationTests.corpus("native-preset", suffix: ".xmp")
    }

    @Test("Golden bytes: the canonical form of an Exposure-only document; it parses back equal and is a fixed point")
    func golden() throws {
        let document = try Self.document([NativePresetSetting(path: "exposure.ev", value: .scalar("+0.37"))])
        let bytes = NativePresetDocumentWriter.encode(document)
        let expected = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:trp="http://ns.truongroom.app/develop-preset/1.0/"
            trp:FormatVersion="1"
            trp:PresetUUID="0123456789ABCDEF0123456789ABCDEF"
            trp:VersionID="20000000-0000-4000-8000-000000000001"
            trp:exposure.ev="+0.37"/>
         </rdf:RDF>
        </x:xmpmeta>

        """
        #expect(String(decoding: bytes, as: UTF8.self) == expected)
        let parsed = try NativePresetDocumentParser.parse(bytes)
        #expect(parsed == document)
        #expect(NativePresetDocumentWriter.encode(parsed) == bytes)
        // The committed seeds 01 and 02 are canonical writer output.
        let root = XMPFixtures.repositoryRoot.appending(path: "Tests/Fixtures/fuzz-seeds/native-preset", directoryHint: .isDirectory)
        for name in ["01-exposure.xmp", "02-sequence.xmp"] {
            let seed = [UInt8](try Data(contentsOf: root.appending(path: name)))
            #expect(NativePresetDocumentWriter.encode(try NativePresetDocumentParser.parse(seed)) == seed, "\(name) is canonical")
        }
    }

    @Test("Settings are sorted by path; sequences become rdf:Seq elements; unknown paths are kept for the reader to report")
    func sortingAndSequences() throws {
        let document = try Self.document([
            NativePresetSetting(path: "toneCurve.master", value: .sequence(["0, 0", "255, 255"])),
            NativePresetSetting(path: "future.setting", value: .scalar("7")),
            NativePresetSetting(path: "exposure.ev", value: .scalar("-1.50")),
        ])
        #expect(document.settings.map(\.path) == ["exposure.ev", "future.setting", "toneCurve.master"])
        let reparsed = try NativePresetDocumentParser.parse(NativePresetDocumentWriter.encode(document))
        #expect(reparsed == document)
        #expect(reparsed.setting("toneCurve.master") == .sequence(["0, 0", "255, 255"]))
        #expect(document.canonicalSettingsText == "exposure.ev\ts:-1.50\nfuture.setting\ts:7\ntoneCurve.master\tq:0, 0|255, 255")
    }

    @Test("The constructor refuses bad identities, paths, values, duplicates and empty or oversized setting lists")
    func constructorRules() {
        func kind(_ settings: [NativePresetSetting], uuid: String? = nil, version: String? = nil) -> ParseFailure.Kind? {
            do {
                _ = try NativePresetDocument(presetUUID: uuid ?? Self.uuid, versionID: version ?? Self.version, settings: settings)
                return nil
            } catch let failure as ParseFailure {
                return failure.kind
            } catch {
                Issue.record("an untyped error")
                return nil
            }
        }
        let exposure = NativePresetSetting(path: "exposure.ev", value: .scalar("+0.10"))
        #expect(kind([exposure]) == nil)
        #expect(kind([exposure], uuid: Self.uuid.lowercased()) == .malformed, "uppercase hex only")
        #expect(kind([exposure], uuid: String(Self.uuid.dropLast())) == .malformed)
        // Self.version has no hex letter (uppercasing it changes nothing): the rule is checked on a version that has some.
        let lettered = "2000000a-0000-4000-8000-0000000000bc"
        #expect(kind([exposure], version: lettered) == nil)
        #expect(kind([exposure], version: lettered.uppercased()) == .malformed, "lowercase hex only")
        #expect(kind([]) == .malformed)
        #expect(kind([exposure, exposure]) == .malformed, "a path at most once")
        for path in ["Exposure.ev", "exposure", "exposure..ev", ".exposure", "exposure.ev.", "exposure.e-v", "exposure.év", "1exposure.ev",
                     String(repeating: "a", count: 62) + ".b1"] {
            #expect(kind([NativePresetSetting(path: path, value: .scalar("1"))]) == .malformed, "\(path)")
        }
        #expect(kind([NativePresetSetting(path: "colorMixer.hue.0", value: .scalar("1"))]) == nil, "index segments are digits")
        #expect(kind([NativePresetSetting(path: "exposure.ev", value: .scalar(""))]) == .malformed)
        #expect(kind([NativePresetSetting(path: "exposure.ev", value: .scalar("é"))]) == .malformed, "printable ASCII only")
        #expect(kind([NativePresetSetting(path: "exposure.ev", value: .scalar(String(repeating: "1", count: 65)))]) == .malformed)
        #expect(kind([NativePresetSetting(path: "a.b", value: .sequence([]))]) == .limitExceeded)
        #expect(kind([NativePresetSetting(path: "a.b", value: .sequence(Array(repeating: "1", count: 65)))]) == .limitExceeded)
        #expect(kind([NativePresetSetting(path: "a.b", value: .sequence([String(repeating: "1", count: 17)]))]) == .malformed)
        let many = (0..<513).map { NativePresetSetting(path: "op.p\($0)", value: .scalar("1")) }
        #expect(kind(many) == .limitExceeded)
        #expect(kind(Array(many.prefix(512))) == nil)
    }

    @Test("Committed seeds meet expect.json")
    func seedExpectations() throws {
        let root = XMPFixtures.repositoryRoot.appending(path: "Tests/Fixtures/fuzz-seeds/native-preset", directoryHint: .isDirectory)
        let expectations = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: root.appending(path: "expect.json"))) as? [String: String]
        )
        #expect(expectations.count >= 10)
        for (name, verdict) in expectations.sorted(by: { $0.key < $1.key }) {
            let failure = Self.failure([UInt8](try Data(contentsOf: root.appending(path: name))))
            if verdict == "accept" {
                #expect(failure == nil, "\(name): \(String(describing: failure))")
            } else {
                #expect(failure?.kind.rawValue == String(verdict.dropFirst("reject:".count)), "\(name): \(String(describing: failure))")
            }
        }
    }

    @Test("Imported Camera Raw presets are never read as native documents, and native documents are not develop presets")
    func separation() throws {
        #expect(Self.failure(XMPBuilder.preset([("Exposure2012", "+0.50")]))?.kind == .malformed)
        let native = NativePresetDocumentWriter.encode(try Self.document([NativePresetSetting(path: "exposure.ev", value: .scalar("+0.50"))]))
        let classified = try CRSClassifierCore.classify(bytes: native, context: .presetFile)
        #expect(classified.documentClass == .noCameraRawSettings, "a native document has no Camera Raw settings: it is never imported as a preset")
    }

    @Test("Seeded mutations: 10,000 inputs end in a round-tripping document or a typed ParseFailure")
    func seededMutations() {
        let corpus = Self.seeds()
        #expect(corpus.count >= 10)
        let tally = XMPMutationTests.run(seed: 0x5_22C1, corpus: corpus) { bytes in
            do {
                let document = try NativePresetDocumentParser.parse(bytes)
                let canonical = NativePresetDocumentWriter.encode(document)
                // As in FuzzNativePresetDocument: canonical bytes that do not parse are a writer bug,
                // never a rejection of the mutated input.
                guard let again = try? NativePresetDocumentParser.parse(canonical) else {
                    Issue.record("the canonical bytes of an accepted mutation do not parse")
                    return nil
                }
                #expect(again == document, "an accepted mutation does not round-trip")
                #expect(NativePresetDocumentWriter.encode(again) == canonical)
                #expect(NativePresetDocument.isExportUUID(document.presetUUID) && !document.settings.isEmpty)
                return nil
            } catch let failure as ParseFailure {
                return failure
            } catch {
                Issue.record("an untyped error escaped the parser")
                return ParseFailure(.malformed, "untyped")
            }
        }
        #expect(tally.iterations == XMPMutationTests.iterations, "\(tally)")
        #expect(tally.accepted > 0 && !tally.rejected.isEmpty, "\(tally)")
    }

    @Test("The preset library manifest accepts origin native (S22c) and still refuses unknown origins")
    func manifestOrigin() {
        #expect(PresetLibraryManifestParser.origins == ["xmpFile", "zipPack", "native"])
    }
}
