import Foundation
import PhotoParsers
import Testing

/// S22a: the strict parser and canonical writer of the preset library manifest (`library.json`
/// v1). Committed seeds against `expect.json`, the writer round trip (byte-identical for
/// canonical seeds), every integrity rule, and the bounds.
@Suite("S22a preset library manifest")
struct PresetLibraryManifestTests {
    static let folder = XMPFixtures.repositoryRoot.appending(path: "Tests/Fixtures/fuzz-seeds/preset-library", directoryHint: .isDirectory)

    static func seed(_ name: String) throws -> [UInt8] {
        [UInt8](try Data(contentsOf: folder.appending(path: name, directoryHint: .notDirectory)))
    }

    static func failure(_ bytes: [UInt8]) -> ParseFailure? {
        do {
            _ = try PresetLibraryManifestParser.parse(bytes)
            return nil
        } catch let failure as ParseFailure {
            return failure
        } catch {
            return nil
        }
    }

    static func classification(sequence: Int64 = 1, capability: String = String(repeating: "c", count: 64)) -> ParsedPresetClassification {
        ParsedPresetClassification(
            capabilityHash: capability, outcome: "fully", counts: ParsedPresetCounts(metadata: 3, supported: 1), applicable: 1, corrections: 0,
            unverifiedMapping: 0, defaultAssumed: 0, warnings: [], classifiedSequence: sequence
        )
    }

    static func version(_ number: Int, ordinal: Int64 = 1, sequence: Int64 = 1) -> ParsedPresetVersion {
        ParsedPresetVersion(
            versionID: String(format: "10000000-0000-4000-8000-%012lx", number), ordinal: ordinal, origin: "xmpFile",
            sourceSHA256: String(format: "%064lx", number), byteLength: 100, typedHash: String(repeating: "b", count: 64),
            tableVersion: "crs-fields/1", createdSequence: sequence, classifications: [classification(sequence: sequence)]
        )
    }

    static func preset(_ number: Int, name: String = "TV Preset") -> ParsedPreset {
        let first = Self.version(number)
        return ParsedPreset(
            presetID: String(format: "20000000-0000-4000-8000-%012lx", number), name: name, group: "TruongRoom Test Vectors", favorite: false,
            externalUUID: nil, createdSequence: 1, deletedSequence: nil, currentVersion: first.versionID, versions: [first]
        )
    }

    @Test("Committed seeds match expect.json; accepted seeds round-trip, and canonical ones byte for byte")
    func seeds() throws {
        let expectations = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: Self.folder.appending(path: "expect.json"))) as? [String: String]
        )
        #expect(expectations.count >= 10)
        for (name, verdict) in expectations.sorted(by: { $0.key < $1.key }) {
            let bytes = try Self.seed(name)
            let failure = Self.failure(bytes)
            if verdict == "accept" {
                #expect(failure == nil, "\(name): \(String(describing: failure))")
                let parsed = try PresetLibraryManifestParser.parse(bytes)
                let encoded = PresetLibraryManifestWriter.encode(parsed)
                #expect(try PresetLibraryManifestParser.parse(encoded) == parsed, "\(name): writer round trip")
                if !name.contains("pretty") { #expect(encoded == bytes, "\(name): a canonical seed re-encodes to the same bytes") }
            } else {
                #expect(failure?.kind.rawValue == String(verdict.dropFirst("reject:".count)), "\(name): \(String(describing: failure))")
            }
        }
    }

    @Test("The writer is canonical: sorted keys, no whitespace, names kept verbatim, quotes and control characters escaped")
    func writer() throws {
        let empty = PresetLibraryManifestWriter.encode(.empty)
        #expect(String(decoding: empty, as: UTF8.self) == "{\"format\":\"app.truongroom.develop-presets\",\"formatVersion\":1,\"presets\":[],\"sequence\":0}")
        var library = ParsedPresetLibrary(sequence: 1, presets: [Self.preset(1, name: "Café “Été” \\ \"q\" — 📷")])
        library.presets[0].externalUUID = "0000000000000000000000000000A001"
        let bytes = PresetLibraryManifestWriter.encode(library)
        #expect(try PresetLibraryManifestParser.parse(bytes) == library)
        let text = String(decoding: bytes, as: UTF8.self)
        #expect(text.contains("\"name\":\"Café “Été” \\\\ \\\"q\\\" — 📷\""))
        #expect(!text.contains("\n") && !text.contains(": "))
        // Independent decoder: Foundation reads the same structure.
        let object = try #require(try JSONSerialization.jsonObject(with: Data(bytes)) as? [String: Any])
        #expect((object["presets"] as? [[String: Any]])?.first?["name"] as? String == "Café “Été” \\ \"q\" — 📷")
    }

    @Test("Integrity rules: unique IDs and sources, ordinals in order, a current version that exists, sequences within the library's")
    func integrity() throws {
        func kind(_ mutate: (inout ParsedPresetLibrary) -> Void) -> ParseFailure.Kind? {
            var library = ParsedPresetLibrary(sequence: 3, presets: [Self.preset(1), Self.preset(2, name: "TV Second")])
            mutate(&library)
            return Self.failure(PresetLibraryManifestWriter.encode(library))?.kind
        }
        #expect(kind { _ in } == nil)
        #expect(kind { $0.presets[1].presetID = $0.presets[0].presetID } == .integrity)
        #expect(kind { $0.presets[1].versions[0].versionID = $0.presets[0].versions[0].versionID; $0.presets[1].currentVersion = $0.presets[0].currentVersion } == .integrity)
        #expect(kind { $0.presets[1].versions[0].sourceSHA256 = $0.presets[0].versions[0].sourceSHA256 } == .integrity)
        #expect(kind { $0.presets[0].currentVersion = "10000000-0000-4000-8000-0000000000ff" } == .integrity)
        #expect(kind { $0.presets[0].versions[0].ordinal = 2 } == .integrity)
        #expect(kind { $0.presets[0].createdSequence = 4 } == .malformed, "created after the library's sequence")
        #expect(kind { $0.presets[0].deletedSequence = 0 } == .malformed, "deleted before it was created")
        #expect(kind { $0.presets[0].deletedSequence = 3 } == nil, "a tombstone")
        #expect(kind { $0.sequence = 0 } == .integrity, "presets need a sequence of at least 1")
        #expect(kind { $0.presets[0].versions[0].classifications.append($0.presets[0].versions[0].classifications[0]) } == .integrity)
        #expect(kind { $0.presets[0].versions.append(Self.version(9, ordinal: 2, sequence: 2)) } == nil, "a second version")
    }

    @Test("Field rules: names, groups, origins, outcomes, warnings, hashes and counts")
    func fields() throws {
        func kind(_ mutate: (inout ParsedPresetLibrary) -> Void) -> ParseFailure.Kind? {
            var library = ParsedPresetLibrary(sequence: 1, presets: [Self.preset(1)])
            mutate(&library)
            return Self.failure(PresetLibraryManifestWriter.encode(library))?.kind
        }
        #expect(kind { $0.presets[0].name = "" } == .malformed)
        #expect(kind { $0.presets[0].name = "   " } == .malformed, "a blank name")
        #expect(kind { $0.presets[0].name = "line\nbreak" } == .malformed, "a control character")
        #expect(kind { $0.presets[0].name = String(repeating: "n", count: 257) } == .malformed)
        #expect(kind { $0.presets[0].name = String(repeating: "n", count: 256) } == nil)
        #expect(kind { $0.presets[0].group = "" } == nil, "no group")
        #expect(kind { $0.presets[0].group = "tab\there" } == .malformed)
        #expect(kind { $0.presets[0].externalUUID = "" } == .malformed)
        #expect(kind { $0.presets[0].presetID = "20000000-0000-4000-8000-00000000000G" } == .malformed)
        #expect(kind { $0.presets[0].presetID = "20000000-0000-4000-8000-00000000000A" } == .malformed, "uppercase")
        #expect(kind { $0.presets[0].versions[0].origin = "folder" } == .malformed)
        #expect(kind { $0.presets[0].versions[0].sourceSHA256 = String(repeating: "A", count: 64) } == .malformed)
        #expect(kind { $0.presets[0].versions[0].byteLength = 0 } == .malformed)
        #expect(kind { $0.presets[0].versions[0].byteLength = (8 << 20) + 1 } == .malformed)
        #expect(kind { $0.presets[0].versions[0].tableVersion = "has space" } == .malformed)
        #expect(kind { $0.presets[0].versions[0].classifications[0].outcome = "great" } == .malformed)
        #expect(kind { $0.presets[0].versions[0].classifications[0].outcome = "needsAdaptive" } == nil)
        #expect(kind { $0.presets[0].versions[0].classifications[0].warnings = ["processVersionOlder", "processVersionAbsent"] } == .malformed, "not ascending")
        #expect(kind { $0.presets[0].versions[0].classifications[0].warnings = ["processVersionAbsent", "processVersionAbsent"] } == .malformed, "repeated")
        #expect(kind { $0.presets[0].versions[0].classifications[0].warnings = ["somethingElse"] } == .malformed)
        #expect(kind { $0.presets[0].versions[0].classifications[0].counts.deferred = -1 } == .malformed)
        #expect(kind { $0.presets[0].versions[0].classifications[0].applicable = 100_001 } == .malformed)
        #expect(kind { $0.presets[0].versions[0].classifications = [] } == nil, "not classified yet")
    }

    @Test("Bounds: 5,000 presets, 64 versions per preset, 4 classifications per version; a wrong format or version is unsupported")
    func bounds() throws {
        var many = ParsedPresetLibrary(sequence: 1, presets: (1...5_000).map { Self.preset($0) })
        #expect(Self.failure(PresetLibraryManifestWriter.encode(many)) == nil)
        many.presets.append(Self.preset(5_001))
        #expect(Self.failure(PresetLibraryManifestWriter.encode(many))?.kind == .limitExceeded)

        var versions = ParsedPresetLibrary(sequence: 1, presets: [Self.preset(1)])
        versions.presets[0].versions = (1...64).map { Self.version($0, ordinal: Int64($0)) }
        #expect(Self.failure(PresetLibraryManifestWriter.encode(versions)) == nil)
        versions.presets[0].versions.append(Self.version(65, ordinal: 65))
        #expect(Self.failure(PresetLibraryManifestWriter.encode(versions))?.kind == .limitExceeded)

        var classified = ParsedPresetLibrary(sequence: 1, presets: [Self.preset(1)])
        classified.presets[0].versions[0].classifications = (0..<4).map { Self.classification(capability: String(format: "%064lx", $0)) }
        #expect(Self.failure(PresetLibraryManifestWriter.encode(classified)) == nil)
        classified.presets[0].versions[0].classifications.append(Self.classification(capability: String(format: "%064lx", 9)))
        #expect(Self.failure(PresetLibraryManifestWriter.encode(classified))?.kind == .limitExceeded)

        #expect(Self.failure(Array("{\"format\":\"something-else\",\"formatVersion\":1,\"presets\":[],\"sequence\":0}".utf8))?.kind == .unsupported)
        #expect(Self.failure(Array("{\"format\":\"app.truongroom.develop-presets\",\"formatVersion\":2,\"presets\":[],\"sequence\":0}".utf8))?.kind == .unsupported)
        #expect(Self.failure(Array("[]".utf8))?.kind == .malformed)
        #expect(Self.failure([UInt8](repeating: 0x20, count: PresetLibraryManifestParser.maximumBytes + 1))?.kind == .limitExceeded)
    }
}
