import Foundation
import PhotoParsers
import Testing

/// The invariants of a recipe the strict decoder accepted, for the S09 operations (`exposure` v1
/// and `basicTone` v1; `basicTone` needs graph 2 or later). Used by the seeded mutation test (T4) and mirrored by the
/// libFuzzer target `FuzzRecipeDecoder`.
enum S09RecipeInvariants {
    static func violations(_ parsed: ParsedRecipe) -> Int {
        var violations = 0
        var exposures = 0, tones = 0
        for operation in parsed.operations {
            switch operation {
            case .exposure:
                if tones > 0 { violations += 1 } // graph order: exposure before basicTone
                exposures += 1
            case .basicTone(let contrast, let highlights, let shadows, let whites, let blacks):
                let fields = [contrast, highlights, shadows, whites, blacks]
                if parsed.graphVersion < 2 { violations += 1 }
                if fields.contains(where: { abs($0) > 100 }) || !fields.contains(where: { $0 != 0 }) { violations += 1 }
                tones += 1
            case .whiteBalance:
                // S08: its own invariants are S08RecipeInvariants; here only its place (first).
                if exposures > 0 || tones > 0 { violations += 1 }
            case .noiseReduction:
                // S13: its own invariants are S13RecipeInvariants; here only its place (before exposure).
                if exposures > 0 || tones > 0 { violations += 1 }
            case .sharpen:
                // S13: after exposure and basicTone; nothing to count here.
                break
            case .detailBand:
                // S14: its own invariants are S14RecipeInvariants; here only its place (before basicTone).
                if tones > 0 { violations += 1 }
            // S10: presence and colorMixer have their own invariants (S10RecipeInvariants); S11: toneCurve (S11RecipeInvariants);
            // S12: colorGrade (S12RecipeInvariants).
            case .presence, .colorMixer, .toneCurve, .colorGrade:
                break
            // S15: postCropVignette and grain have theirs too (S15RecipeInvariants).
            case .postCropVignette, .grain:
                break
            case .crop(let crop):
                // S16: graph 3 only, after exposure and tone, not every field at its default.
                if parsed.graphVersion < 3 || crop.isDefault { violations += 1 }
            case .perspective(let perspective):
                // S16b: graph 3 only, not every field at its default.
                if parsed.graphVersion < 3 || perspective.isDefault { violations += 1 }
            case .lensProfile, .lensManual, .cameraLook:
                // S17b: their own invariants are S17bRecipeInvariants; here only graph 3 and their place (before exposure).
                // S18a: cameraLook has its own tests (S18CameraLookFileTests); the same place rule holds for it.
                if parsed.graphVersion < 3 || exposures > 0 || tones > 0 { violations += 1 }
            case .caAuto:
                // S17c: its own invariants are S17cRecipeInvariants; here only graph 3.
                if parsed.graphVersion < 3 { violations += 1 }
            case .defringe:
                // S17d: its own invariants are S17dRecipeInvariants; here only graph 3.
                if parsed.graphVersion < 3 { violations += 1 }
            case .dehaze:
                // ADR-130: its own invariants are in S14RecipeInvariants; here graph 3 and its place (after exposure, before basicTone).
                if parsed.graphVersion < 3 || tones > 0 { violations += 1 }
            }
        }
        if exposures > 1 || tones > 1 { violations += 1 }
        return violations
    }
}

/// U-REC (parser half) and graph-version gating (S09 brief section 2; C-11): graph 1 and 2,
/// `basicTone` v1 with its exact key set, integer and range checks, the canonical operation
/// order, and the white-balance slot that is declared but unsupported until S08.
@Suite("S09 RecipeDecoder: graph v2 and basicTone v1")
struct S09RecipeDecoderTests {
    static let asset = RecipeDecoderTests.asset
    static let exposure = #"{"id":"exposure","params":{"ev":0.37},"version":1}"#

    static func tone(_ params: String = #"{"blacks":-5,"contrast":12,"highlights":0,"shadows":0,"whites":9}"#, version: String = "1") -> String {
        #"{"id":"basicTone","params":\#(params),"version":\#(version)}"#
    }

    func decode(_ operations: String, graph: String = "2") throws -> ParsedRecipe {
        try RecipeDecoder.decode(RecipeDecoderTests.recipe(operations: "[\(operations)]", graph: graph), expectedAssetID: Self.asset)
    }

    func failure(_ operations: String, graph: String = "2") -> ParseFailure? {
        do {
            _ = try decode(operations, graph: graph)
            return nil
        } catch {
            return (error as Any) as? ParseFailure
        }
    }

    static func fixtureURL(_ name: String, filePath: String = #filePath) -> URL {
        URL(fileURLWithPath: filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Tests/Fixtures/\(name)")
    }

    // MARK: Graph versions

    @Test("Graph 1 and 2 decode (graph 3: G3RecipeDecoderTests); graph 4 and 0 do not; a v1 baseline stays v1")
    func graphVersions() throws {
        #expect(RecipeDecoder.supportedGraphVersions == [1, 2, 3])
        let v1 = try RecipeDecoder.decode(RecipeDecoderTests.recipe(graph: "1"))
        let v2 = try RecipeDecoder.decode(RecipeDecoderTests.recipe(graph: "2"))
        #expect(v1.graphVersion == 1 && v2.graphVersion == 2 && v1.operations.isEmpty && v2.operations.isEmpty)
        #expect(failure("", graph: "4")?.kind == .unsupported)
        #expect(failure("", graph: "0")?.kind == .malformed)
        #expect(failure("", graph: "2.0")?.kind == .malformed)
        #expect(failure("", graph: "\"2\"")?.kind == .malformed)
    }

    @Test("Under graph 1 only exposure is allowed: basicTone or whiteBalance there is malformed")
    func graphOneGate() throws {
        #expect(try decode(Self.exposure, graph: "1").operations == [.exposure(hundredths: 37)])
        #expect(failure(Self.tone(), graph: "1")?.kind == .malformed)
        #expect(failure(Self.tone(), graph: "1")?.reason == "basicTone is not an operation of graph 1")
        let whiteBalance = #"{"id":"whiteBalance","params":{"mode":"custom","temperature":5300,"tint":16},"version":1}"#
        #expect(failure(whiteBalance, graph: "1")?.kind == .malformed)
    }

    // MARK: basicTone v1

    @Test("basicTone v1 decodes with exposure before it, alone, and at the range ends")
    func basicTone() throws {
        #expect(try decode(Self.tone()).operations == [.basicTone(contrast: 12, highlights: 0, shadows: 0, whites: 9, blacks: -5)])
        #expect(try decode(Self.exposure + "," + Self.tone()).operations
            == [.exposure(hundredths: 37), .basicTone(contrast: 12, highlights: 0, shadows: 0, whites: 9, blacks: -5)])
        let ends = Self.tone(#"{"blacks":-100,"contrast":100,"highlights":0,"shadows":0,"whites":-100}"#)
        #expect(try decode(ends).operations == [.basicTone(contrast: 100, highlights: 0, shadows: 0, whites: -100, blacks: -100)])
        // The reserved fields are part of the schema: the parser reads them (the catalog codec
        // refuses them while ADR-058.2 blocks Highlights/Shadows).
        let reserved = Self.tone(#"{"blacks":-5,"contrast":12,"highlights":-30,"shadows":18,"whites":9}"#)
        #expect(try decode(reserved).operations == [.basicTone(contrast: 12, highlights: -30, shadows: 18, whites: 9, blacks: -5)])
    }

    @Test("basicTone rejections: all zero, out of range, non-integer, wrong key set, wrong types")
    func basicToneRejections() {
        let cases: [(String, String)] = [
            (#"{"blacks":0,"contrast":0,"highlights":0,"shadows":0,"whites":0}"#, "all zero"),
            (#"{"blacks":0,"contrast":101,"highlights":0,"shadows":0,"whites":0}"#, "above range"),
            (#"{"blacks":-101,"contrast":0,"highlights":0,"shadows":0,"whites":0}"#, "below range"),
            (#"{"blacks":0,"contrast":12.5,"highlights":0,"shadows":0,"whites":0}"#, "fraction"),
            (#"{"blacks":0,"contrast":12.0,"highlights":0,"shadows":0,"whites":0}"#, "integer spelled as a fraction"),
            (#"{"blacks":0,"contrast":1e1,"highlights":0,"shadows":0,"whites":0}"#, "exponent"),
            (#"{"blacks":0,"contrast":"12","highlights":0,"shadows":0,"whites":0}"#, "string"),
            (#"{"blacks":0,"contrast":true,"highlights":0,"shadows":0,"whites":0}"#, "boolean"),
            (#"{"blacks":0,"contrast":null,"highlights":0,"shadows":0,"whites":0}"#, "null"),
            (#"{"blacks":0,"contrast":12,"highlights":0,"whites":0}"#, "missing shadows"),
            (#"{"blacks":0,"contrast":12,"highlights":0,"shadows":0,"whites":0,"clarity":3}"#, "extra key"),
            (#"{"contrast":12}"#, "one key"),
            (#"{}"#, "no keys"),
            (#"[12,0,0,0,0]"#, "array"),
            (#"{"blacks":0,"contrast":9223372036854775807,"highlights":0,"shadows":0,"whites":0}"#, "Int64 max"),
        ]
        for (params, name) in cases {
            #expect(failure(Self.tone(params))?.kind == .malformed, "\(name)")
        }
        // ADR-144: version 2 (T10 Whites/Blacks) is declared with the same parameters, so the later version is 3.
        #expect(failure(Self.tone(version: "3"))?.kind == .unsupported, "a later basicTone version needs a newer build")
        #expect(failure(#"{"id":"basicTone","params":{"blacks":0,"contrast":12,"highlights":0,"shadows":0,"whites":0},"version":1,"x":1}"#)?.kind == .malformed)
    }

    @Test("The canonical order whiteBalance → exposure → basicTone: any other order or a duplicate is malformed")
    func orderAndDuplicates() {
        #expect(failure(Self.tone() + "," + Self.exposure)?.reason == "operations are not in the graph order")
        #expect(failure(Self.tone() + "," + Self.tone())?.reason == "basicTone appears twice")
        #expect(failure(Self.exposure + "," + Self.exposure)?.reason == "exposure appears twice")
        #expect(failure(Self.exposure + "," + Self.tone() + "," + Self.exposure)?.kind == .malformed)
        // A duplicate is malformed even when the second one has a version nobody knows.
        #expect(failure(Self.tone() + "," + Self.tone(version: "9"))?.kind == .malformed)
    }

    @Test("The white-balance slot is first in the order; since S08 its operation decodes (S08RecipeDecoderTests has its rules)")
    func whiteBalanceSlot() throws {
        let whiteBalance = #"{"id":"whiteBalance","params":{"mode":"custom","temperature":5300,"tint":16},"version":1}"#
        #expect(try decode(whiteBalance).operations == [.whiteBalance(mode: "custom", temperature: 5300, tint: 16)])
        #expect(try decode(whiteBalance + "," + Self.exposure + "," + Self.tone()).operations.map(\.id) == ["whiteBalance", "exposure", "basicTone"])
        // Its slot is first: after exposure it is out of order (malformed wins over unsupported).
        #expect(failure(Self.exposure + "," + whiteBalance)?.kind == .malformed)
        // Canonical positions in graph v3's order (G3): whiteBalance first, exposure sixth,
        // basicTone ninth.
        #expect(RecipeDecoder.graphSlot("whiteBalance") == 0 && RecipeDecoder.graphSlot("exposure") == 5
            && RecipeDecoder.graphSlot("basicTone") == 8 && RecipeDecoder.graphSlot("contrast") == nil)
    }

    // MARK: Fixtures

    struct Golden: Decodable {
        struct Tone: Decodable {
            let contrast: Int
            let highlights: Int
            let shadows: Int
            let whites: Int
            let blacks: Int
        }

        struct Fixture: Decodable {
            let name: String
            let bytes: String
            let graphVersion: UInt32
            let exposureHundredths: Int
            let tone: Tone
            let pinned: Bool
        }

        let asset: String
        let fixtures: [Fixture]
    }

    @Test("U-REC: every golden recipe decodes to exactly its recorded content")
    func goldenRecipes() throws {
        let golden = try JSONDecoder().decode(Golden.self, from: Data(contentsOf: Self.fixtureURL("recipes/s09-golden.json")))
        #expect(golden.fixtures.count >= 12)
        for fixture in golden.fixtures {
            let parsed = try RecipeDecoder.decode(Array(fixture.bytes.utf8), expectedAssetID: golden.asset)
            #expect(parsed.graphVersion == fixture.graphVersion, "\(fixture.name)")
            var expected: [ParsedOperation] = []
            if fixture.exposureHundredths != 0 { expected.append(.exposure(hundredths: fixture.exposureHundredths)) }
            let tone = fixture.tone
            if [tone.contrast, tone.highlights, tone.shadows, tone.whites, tone.blacks].contains(where: { $0 != 0 }) {
                expected.append(.basicTone(contrast: tone.contrast, highlights: tone.highlights, shadows: tone.shadows, whites: tone.whites,
                                           blacks: tone.blacks))
            }
            #expect(parsed.operations == expected, "\(fixture.name)")
            if case .pinned = parsed.providerConfig {
                #expect(fixture.pinned, "\(fixture.name)")
            } else {
                #expect(!fixture.pinned, "\(fixture.name)")
            }
            #expect(S09RecipeInvariants.violations(parsed) == 0, "\(fixture.name)")
        }
    }

    struct SeedExpectations: Decodable {
        struct Outcome: Decodable {
            let parser: String
        }

        let seeds: [String: Outcome]
    }

    @Test("Every S09 fuzz seed has its listed outcome (ok, malformed or unsupported)")
    func seedOutcomes() throws {
        let expectations = try JSONDecoder().decode(SeedExpectations.self, from: Data(contentsOf: Self.fixtureURL("recipes/s09-seed-expect.json")))
        #expect(expectations.seeds.count == 14)
        for (name, outcome) in expectations.seeds.sorted(by: { $0.key < $1.key }) {
            let bytes = [UInt8](try Data(contentsOf: Self.fixtureURL("fuzz-seeds/recipe/\(name)")))
            let observed: String
            do {
                let parsed = try RecipeDecoder.decode(bytes, expectedAssetID: Self.asset)
                observed = "ok"
                #expect(S09RecipeInvariants.violations(parsed) == 0, "\(name)")
            } catch {
                observed = ((error as Any) as? ParseFailure)?.kind.rawValue ?? "other"
            }
            #expect(observed == outcome.parser, "\(name)")
        }
    }
}
