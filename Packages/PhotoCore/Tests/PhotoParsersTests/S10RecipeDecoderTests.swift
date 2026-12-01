import Foundation
import Testing
// Testable: the invariant checker's own test builds `ParsedRecipe` values directly.
@testable import PhotoParsers

/// The invariants of a recipe the strict decoder accepted, for the S10 operations (`presence`
/// v1 and `colorMixer` v1, graph 3 only). Used by the seeded mutation test (T4) and mirrored by
/// the libFuzzer target `FuzzRecipeDecoder`.
enum S10RecipeInvariants {
    static func violations(_ parsed: ParsedRecipe) -> Int {
        var violations = 0
        var presences = 0, mixers = 0
        for operation in parsed.operations {
            switch operation {
            case .presence(let saturation, let vibrance):
                if parsed.graphVersion < 3 { violations += 1 }
                if abs(saturation) > 100 || abs(vibrance) > 100 || (saturation == 0 && vibrance == 0) { violations += 1 }
                if mixers > 0 { violations += 1 } // graph order: presence before colorMixer
                presences += 1
            case .colorMixer(let mode, let hue, let saturation, let luminance, let gray):
                if parsed.graphVersion < 3 { violations += 1 }
                let lists = [hue, saturation, luminance, gray]
                if mode != "color" && mode != "grayscale" { violations += 1 }
                if lists.contains(where: { $0.count != 8 }) { violations += 1 }
                if lists.contains(where: { list in list.contains(where: { abs($0) > 100 }) }) { violations += 1 }
                if mode == "color", !lists.contains(where: { list in list.contains(where: { $0 != 0 }) }) { violations += 1 }
                mixers += 1
            // S12: colorGrade has its own invariants (S12RecipeInvariants).
            case .exposure, .basicTone, .toneCurve, .colorGrade, .postCropVignette, .grain, .crop, .perspective:
                break
            // S08/S13/S14 operations have their own invariants (rehearsal: the switch is exhaustive again).
            case .whiteBalance, .noiseReduction, .detailBand, .sharpen:
                break
            // S17b: the lens operations have theirs (S17bRecipeInvariants).
            case .lensProfile, .lensManual:
                break
            // S17c: caAuto has its own (S17cRecipeInvariants).
            case .caAuto:
                break
            // S18a: cameraLook has its own tests (S18CameraLookFileTests).
            case .cameraLook:
                break
            // S17d: defringe has its own (S17dRecipeInvariants).
            case .defringe:
                break
            // ADR-130: dehaze has its own (S14RecipeInvariants).
            case .dehaze:
                break
            }
        }
        if presences > 1 || mixers > 1 { violations += 1 }
        return violations
    }
}

/// U-REC3 (parser half) for S10: `presence` v1 and `colorMixer` v1 with their exact key sets,
/// integer, range and list-length checks, the mode enum, the graph-3 gate and the canonical
/// order; the golden recipes and every S10 fuzz seed.
@Suite("S10 RecipeDecoder: presence v1 and colorMixer v1")
struct S10RecipeDecoderTests {
    static let asset = RecipeDecoderTests.asset
    static let zeros = "[0,0,0,0,0,0,0,0]"

    static func presence(_ params: String = #"{"saturation":-3,"vibrance":11}"#, version: String = "1") -> String {
        #"{"id":"presence","params":\#(params),"version":\#(version)}"#
    }

    static func mixerParams(mode: String = #""color""#, hue: String = zeros, saturation: String = zeros, luminance: String = zeros,
                            gray: String = zeros) -> String {
        #"{"gray":\#(gray),"hue":\#(hue),"luminance":\#(luminance),"mode":\#(mode),"saturation":\#(saturation)}"#
    }

    static func mixer(_ params: String = mixerParams(saturation: "[0,-20,0,0,0,15,0,0]"), version: String = "1") -> String {
        #"{"id":"colorMixer","params":\#(params),"version":\#(version)}"#
    }

    func decode(_ operations: String, graph: String = "3") throws -> ParsedRecipe {
        try RecipeDecoder.decode(RecipeDecoderTests.recipe(operations: "[\(operations)]", graph: graph), expectedAssetID: Self.asset)
    }

    func failure(_ operations: String, graph: String = "3") -> ParseFailure? {
        do {
            _ = try decode(operations, graph: graph)
            return nil
        } catch {
            return (error as Any) as? ParseFailure
        }
    }

    // MARK: presence v1

    @Test("presence v1 decodes alone, at the range ends, with one field 0, and after exposure and basicTone")
    func presence() throws {
        #expect(try decode(Self.presence()).operations == [.presence(saturation: -3, vibrance: 11)])
        #expect(try decode(Self.presence(#"{"saturation":100,"vibrance":-100}"#)).operations == [.presence(saturation: 100, vibrance: -100)])
        #expect(try decode(Self.presence(#"{"saturation":0,"vibrance":1}"#)).operations == [.presence(saturation: 0, vibrance: 1)])
        #expect(try decode(Self.presence(#"{"vibrance":11,"saturation":-3}"#)).operations == [.presence(saturation: -3, vibrance: 11)],
                "the parser reads members by key; the writer's re-encode gate requires the sorted spelling")
        let all = S09RecipeDecoderTests.exposure + "," + S09RecipeDecoderTests.tone() + "," + Self.presence()
        #expect(try decode(all).operations.map(\.id) == ["exposure", "basicTone", "presence"])
        #expect(RecipeDecoder.presenceKeys == ["saturation", "vibrance"] && RecipeDecoder.graphSlot("presence") == 9)
    }

    @Test("presence rejections: all zero, out of range, non-integer, wrong key set, wrong types, later version")
    func presenceRejections() {
        let cases: [(String, String)] = [
            (#"{"saturation":0,"vibrance":0}"#, "all zero"),
            (#"{"saturation":101,"vibrance":0}"#, "above range"),
            (#"{"saturation":0,"vibrance":-101}"#, "below range"),
            (#"{"saturation":1.5,"vibrance":0}"#, "fraction"),
            (#"{"saturation":1.0,"vibrance":0}"#, "integer spelled as a fraction"),
            (#"{"saturation":1e1,"vibrance":0}"#, "exponent"),
            (#"{"saturation":"1","vibrance":0}"#, "string"),
            (#"{"saturation":true,"vibrance":0}"#, "boolean"),
            (#"{"saturation":null,"vibrance":11}"#, "null"),
            (#"{"vibrance":11}"#, "missing saturation"),
            (#"{"saturation":0,"vibrance":11,"clarity":3}"#, "extra key"),
            (#"{}"#, "no keys"),
            (#"[0,11]"#, "array"),
            (#"11"#, "number"),
            (#"{"saturation":9223372036854775807,"vibrance":0}"#, "Int64 max"),
        ]
        for (params, name) in cases {
            #expect(failure(Self.presence(params))?.kind == .malformed, "\(name)")
        }
        #expect(failure(Self.presence(#"{"saturation":0,"vibrance":0}"#))?.reason == "presence with every field 0 is encoded as no operation")
        // ADR-144: version 2 (vibrance v2) is declared with the same parameters, so the later version is 3.
        #expect(failure(Self.presence(version: "3"))?.kind == .unsupported, "a later presence version needs a newer build")
        #expect(failure(Self.presence(version: "3"))?.reason == "operation presence version 3 is not available in this build")
        #expect(failure(#"{"id":"presence","params":{"saturation":0,"vibrance":11},"version":1,"x":1}"#)?.kind == .malformed)
    }

    // MARK: colorMixer v1

    @Test("colorMixer v1 decodes in both modes; stored-but-inert values are read like the others (0.6)")
    func colorMixer() throws {
        let zeros = [Int](repeating: 0, count: 8)
        #expect(try decode(Self.mixer()).operations
            == [.colorMixer(mode: "color", hue: zeros, saturation: [0, -20, 0, 0, 0, 15, 0, 0], luminance: zeros, gray: zeros)])
        let grayscale = Self.mixer(Self.mixerParams(mode: #""grayscale""#))
        #expect(try decode(grayscale).operations == [.colorMixer(mode: "grayscale", hue: zeros, saturation: zeros, luminance: zeros, gray: zeros)],
                "Black & White with the mix at zero is an operation (it renders)")
        let storedGray = Self.mixer(Self.mixerParams(gray: "[0,40,0,0,0,0,0,0]"))
        #expect(try decode(storedGray).operations == [.colorMixer(mode: "color", hue: zeros, saturation: zeros, luminance: zeros,
                                                                  gray: [0, 40, 0, 0, 0, 0, 0, 0])], "a B&W mix stored in Color")
        let ends = Self.mixer(Self.mixerParams(hue: "[100,-100,100,-100,100,-100,100,-100]", luminance: "[-100,0,0,0,0,0,0,100]"))
        #expect(try decode(ends).operations == [.colorMixer(mode: "color", hue: [100, -100, 100, -100, 100, -100, 100, -100], saturation: zeros,
                                                            luminance: [-100, 0, 0, 0, 0, 0, 0, 100], gray: zeros)])
        #expect(RecipeDecoder.colorMixerKeys == ["gray", "hue", "luminance", "mode", "saturation"])
        #expect(RecipeDecoder.colorMixerModes == ["color", "grayscale"] && RecipeDecoder.colorMixerBandCount == 8)
        #expect(RecipeDecoder.graphSlot("colorMixer") == 11)
    }

    @Test("colorMixer rejections: color mode all zero, list lengths, ranges, non-integers, modes, key set, later version")
    func colorMixerRejections() {
        let sat = "[0,-20,0,0,0,15,0,0]"
        let cases: [(String, String)] = [
            (Self.mixerParams(), "color mode with every value 0"),
            (Self.mixerParams(hue: "[0,0,0,0,0,0,0]", saturation: sat), "seven hue values"),
            (Self.mixerParams(saturation: sat, gray: "[0,0,0,0,0,0,0,0,0]"), "nine gray values"),
            (Self.mixerParams(saturation: "[]"), "empty list"),
            (Self.mixerParams(saturation: sat, luminance: "[0,0,0,0,0,0,0,-101]"), "below range"),
            (Self.mixerParams(hue: "[101,0,0,0,0,0,0,0]"), "above range"),
            (Self.mixerParams(hue: "[0.5,0,0,0,0,0,0,0]"), "fraction"),
            (Self.mixerParams(hue: "[1.0,0,0,0,0,0,0,0]"), "integer spelled as a fraction"),
            (Self.mixerParams(hue: #"["1",0,0,0,0,0,0,0]"#), "string in a list"),
            (Self.mixerParams(hue: "[[1],0,0,0,0,0,0,0]"), "nested list"),
            (Self.mixerParams(hue: "[null,0,0,0,0,0,0,0]"), "null in a list"),
            (Self.mixerParams(hue: "5", saturation: sat), "a number for a list"),
            (Self.mixerParams(hue: #"{"red":5}"#, saturation: sat), "an object for a list"),
            (Self.mixerParams(mode: #""sepia""#, saturation: sat), "unknown mode"),
            (Self.mixerParams(mode: #""Color""#, saturation: sat), "mode in another case"),
            (Self.mixerParams(mode: "1", saturation: sat), "mode as a number"),
            (Self.mixerParams(mode: "null", saturation: sat), "mode null"),
            (#"{"gray":\#(Self.zeros),"hue":\#(Self.zeros),"luminance":\#(Self.zeros),"saturation":\#(sat)}"#, "missing mode"),
            (#"{"hue":\#(Self.zeros),"luminance":\#(Self.zeros),"mode":"color","saturation":\#(sat)}"#, "missing gray"),
            (#"{"gray":\#(Self.zeros),"hue":\#(Self.zeros),"luminance":\#(Self.zeros),"mode":"color","pointColor":[],"saturation":\#(sat)}"#, "extra key"),
            ("{}", "no keys"),
            ("[]", "array"),
        ]
        for (params, name) in cases {
            #expect(failure(Self.mixer(params))?.kind == .malformed, "\(name)")
        }
        #expect(failure(Self.mixer(Self.mixerParams()))?.reason == "colorMixer in color mode with every value 0 is encoded as no operation")
        #expect(failure(Self.mixer(version: "2"))?.kind == .unsupported, "a later colorMixer version needs a newer build")
        #expect(failure(Self.mixer(version: "0"))?.kind == .malformed)
    }

    // MARK: Graph gate and order

    @Test("Graph gate: presence and colorMixer are operations of graph 3 only; under graph 1 or 2 they are malformed")
    func graphGate() {
        for graph in ["1", "2"] {
            #expect(failure(Self.presence(), graph: graph)?.kind == .malformed, "presence under graph \(graph)")
            #expect(failure(Self.presence(), graph: graph)?.reason == "presence is not an operation of graph \(graph)")
            #expect(failure(Self.mixer(), graph: graph)?.reason == "colorMixer is not an operation of graph \(graph)")
        }
        #expect(failure(Self.presence(), graph: "3") == nil && failure(Self.mixer(), graph: "3") == nil)
    }

    @Test("Canonical order: exposure → basicTone → presence → (toneCurve) → colorMixer; any other order or a duplicate is malformed; a still-unavailable kind beside them is unsupported")
    func orderAndDuplicates() throws {
        let exposure = S09RecipeDecoderTests.exposure, tone = S09RecipeDecoderTests.tone()
        #expect(try decode([exposure, tone, Self.presence(), Self.mixer()].joined(separator: ",")).operations.map(\.id)
            == ["exposure", "basicTone", "presence", "colorMixer"])
        #expect(try decode(Self.presence() + "," + Self.mixer()).operations.count == 2)
        #expect(failure(Self.mixer() + "," + Self.presence())?.reason == "operations are not in the graph order")
        #expect(failure(Self.presence() + "," + tone)?.reason == "operations are not in the graph order")
        #expect(failure(Self.mixer() + "," + exposure)?.reason == "operations are not in the graph order")
        #expect(failure(Self.presence() + "," + Self.presence())?.reason == "presence appears twice")
        #expect(failure(Self.mixer() + "," + Self.mixer())?.reason == "colorMixer appears twice")
        // A duplicate is malformed even when the second one has a version nobody knows.
        #expect(failure(Self.presence() + "," + Self.presence(version: "9"))?.kind == .malformed)
        // A declared kind this build still cannot read beside them (the camera look, S18; until S11 this was the
        // tone curve slot between them): unsupported, never skipped; a fault in an S10 operation next to it still wins.
        // S18a made cameraLook available: the reserved kind before presence used here is dehaze (ADR-062 item 4).
        let look = #"{"id":"dehaze","params":{},"version":2}"#
        #expect(failure(look + "," + Self.presence() + "," + Self.mixer())?.kind == .unsupported)
        #expect(failure(look + "," + Self.presence() + "," + Self.mixer())?.reason == "operation dehaze version 2 is not available in this build")
        #expect(failure(look + "," + Self.presence() + "," + Self.mixer(Self.mixerParams()))?.kind == .malformed)
        #expect(failure(look + "," + Self.presence(#"{"saturation":0,"vibrance":0}"#))?.kind == .malformed)
    }

    // MARK: Fixtures

    struct Golden: Decodable {
        struct Presence: Decodable {
            let saturation: Int
            let vibrance: Int
        }

        struct Mixer: Decodable {
            let mode: String
            let hue: [Int]
            let saturation: [Int]
            let luminance: [Int]
            let gray: [Int]
        }

        struct Fixture: Decodable {
            let name: String
            let bytes: String
            let graphVersion: UInt32
            let exposureHundredths: Int
            let tone: S09RecipeDecoderTests.Golden.Tone
            let presence: Presence
            let mixer: Mixer
            let kinds: [String]
        }

        let asset: String
        let recipes: [Fixture]
    }

    @Test("U-REC3: every golden S10 recipe decodes to exactly its recorded content, in the canonical order")
    func goldenRecipes() throws {
        let golden = try JSONDecoder().decode(Golden.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/s10-golden.json")))
        #expect(golden.recipes.count >= 12)
        let zeros = [Int](repeating: 0, count: 8)
        for fixture in golden.recipes {
            let parsed = try RecipeDecoder.decode(Array(fixture.bytes.utf8), expectedAssetID: golden.asset)
            #expect(parsed.graphVersion == 3 && fixture.graphVersion == 3, "\(fixture.name)")
            var expected: [ParsedOperation] = []
            if fixture.exposureHundredths != 0 { expected.append(.exposure(hundredths: fixture.exposureHundredths)) }
            let tone = fixture.tone
            if [tone.contrast, tone.highlights, tone.shadows, tone.whites, tone.blacks].contains(where: { $0 != 0 }) {
                expected.append(.basicTone(contrast: tone.contrast, highlights: tone.highlights, shadows: tone.shadows, whites: tone.whites,
                                           blacks: tone.blacks))
            }
            if fixture.presence.saturation != 0 || fixture.presence.vibrance != 0 {
                expected.append(.presence(saturation: fixture.presence.saturation, vibrance: fixture.presence.vibrance))
            }
            let mixer = fixture.mixer
            if mixer.mode != "color" || [mixer.hue, mixer.saturation, mixer.luminance, mixer.gray].contains(where: { $0 != zeros }) {
                expected.append(.colorMixer(mode: mixer.mode, hue: mixer.hue, saturation: mixer.saturation, luminance: mixer.luminance,
                                            gray: mixer.gray))
            }
            #expect(parsed.operations == expected && parsed.operations.map(\.id) == fixture.kinds, "\(fixture.name)")
            #expect(S10RecipeInvariants.violations(parsed) == 0 && G3RecipeInvariants.violations(parsed) == 0
                && S09RecipeInvariants.violations(parsed) == 0, "\(fixture.name)")
        }
    }

    struct SeedExpectations: Decodable {
        struct Outcome: Decodable {
            let bytes: String
            let parser: String
        }

        let seeds: [String: Outcome]
    }

    @Test("Every S10 fuzz seed is the committed file and has its listed outcome (ok, malformed or unsupported)")
    func seedOutcomes() throws {
        let expectations = try JSONDecoder().decode(
            SeedExpectations.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/s10-seed-expect.json"))
        )
        #expect(expectations.seeds.count == 29)
        var outcomes: [String: Int] = [:]
        for (name, seed) in expectations.seeds.sorted(by: { $0.key < $1.key }) {
            let committed = try Data(contentsOf: S09RecipeDecoderTests.fixtureURL("fuzz-seeds/recipe/\(name)"))
            #expect(committed == Data(seed.bytes.utf8), "\(name): the seed file is the fixture's bytes")
            let observed: String
            do {
                let parsed = try RecipeDecoder.decode([UInt8](committed), expectedAssetID: Self.asset)
                observed = "ok"
                #expect(S10RecipeInvariants.violations(parsed) == 0 && G3RecipeInvariants.violations(parsed) == 0, "\(name)")
            } catch {
                observed = ((error as Any) as? ParseFailure)?.kind.rawValue ?? "other"
            }
            #expect(observed == seed.parser, "\(name)")
            outcomes[observed, default: 0] += 1
        }
        #expect(outcomes["ok", default: 0] == 7 && outcomes["malformed", default: 0] == 19 && outcomes["unsupported", default: 0] == 3, "\(outcomes)")
    }

    @Test("The invariant checker itself: it finds a graph, range, length, mode, identity and duplicate violation")
    func invariantsFindFaults() {
        let zeros = [Int](repeating: 0, count: 8)
        func recipe(_ operations: [ParsedOperation], graph: UInt32 = 3) -> ParsedRecipe {
            ParsedRecipe(schemaVersion: 1, graphVersion: graph, sourceAssetID: Self.asset, providerConfig: .providerDefault(kind: "cameraRaw"),
                         operations: operations, acceptedArtifacts: [])
        }
        let good = ParsedOperation.colorMixer(mode: "grayscale", hue: zeros, saturation: zeros, luminance: zeros, gray: zeros)
        #expect(S10RecipeInvariants.violations(recipe([.presence(saturation: 1, vibrance: 0), good])) == 0)
        #expect(S10RecipeInvariants.violations(recipe([.presence(saturation: 1, vibrance: 0)], graph: 2)) == 1)
        #expect(S10RecipeInvariants.violations(recipe([.presence(saturation: 0, vibrance: 0)])) == 1)
        #expect(S10RecipeInvariants.violations(recipe([.presence(saturation: 101, vibrance: 0)])) == 1)
        #expect(S10RecipeInvariants.violations(recipe([good, .presence(saturation: 1, vibrance: 0)])) == 1, "order")
        #expect(S10RecipeInvariants.violations(recipe([good, good])) == 1, "duplicate")
        #expect(S10RecipeInvariants.violations(recipe([.colorMixer(mode: "color", hue: zeros, saturation: zeros, luminance: zeros, gray: zeros)])) == 1)
        #expect(S10RecipeInvariants.violations(recipe([.colorMixer(mode: "sepia", hue: zeros, saturation: zeros, luminance: zeros, gray: zeros)])) == 1)
        #expect(S10RecipeInvariants.violations(recipe([.colorMixer(mode: "grayscale", hue: [0], saturation: zeros, luminance: zeros, gray: zeros)])) == 1)
        #expect(S10RecipeInvariants.violations(recipe([.colorMixer(mode: "grayscale", hue: zeros, saturation: zeros, luminance: zeros,
                                                                   gray: [0, 0, 0, 0, 0, 0, 0, 500])])) == 1)
    }
}
