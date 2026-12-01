import Foundation
import Testing
@testable import PhotoParsers

/// The invariants of a recipe the strict decoder accepted, for `detailBand` v1 (S14): at most once,
/// only under graph 3, after exposure and before basicTone and sharpen, both fields integers in
/// −100…100, never both 0; ADR-130: a decoded `dehaze` is version 1, before detailBand, −100…100 and never 0. Used by the
/// seeded mutation test (T4) and mirrored by the libFuzzer target `FuzzRecipeDecoder`.
enum S14RecipeInvariants {
    static func violations(_ parsed: ParsedRecipe) -> Int {
        var violations = 0
        var bands = 0, laterThanBand = 0
        for operation in parsed.operations {
            switch operation {
            case .detailBand(let clarity, let texture, let version):
                if parsed.graphVersion < 3 { violations += 1 }
                if version != 1 && version != 2 { violations += 1 }
                if laterThanBand > 0 { violations += 1 }
                if abs(clarity) > 100 || abs(texture) > 100 || (clarity == 0 && texture == 0) { violations += 1 }
                bands += 1
            case .basicTone, .sharpen, .presence, .colorMixer, .toneCurve, .colorGrade, .postCropVignette, .grain, .crop, .perspective, .caAuto, .defringe:
                laterThanBand += 1
            case .exposure, .whiteBalance, .noiseReduction, .lensProfile, .lensManual, .cameraLook:
                if bands > 0 { violations += 1 }
            case .dehaze(let amount, let version):
                if parsed.graphVersion < 3 || bands > 0 || amount == 0 || abs(amount) > 100 || version != 1 { violations += 1 }
            }
        }
        if bands > 1 { violations += 1 }
        return violations
    }
}

/// U-REC (parser half) for S14 (operator sheet 0.10; brief section 4): `detailBand` v1 with its
/// exact key set, integer and range checks, "both 0 is no operation", its place in the canonical
/// order (after exposure, before basicTone), the graph gate, the goldens and the fuzz seeds; and
/// `dehaze`: version 1 decodes since ADR-130 (`DehazeRecipeTests`); a later version is unsupported whatever its
/// parameters, malformed only for structure (order, duplicate, graph gate).
@Suite("S14 RecipeDecoder: detailBand v1; a later dehaze version refused")
struct S14RecipeDecoderTests {
    static let asset = RecipeDecoderTests.asset
    static let exposure = S09RecipeDecoderTests.exposure
    static let tone = S09RecipeDecoderTests.tone()

    static func band(_ params: String = #"{"clarity":-12,"texture":11}"#, version: String = "1") -> String {
        #"{"id":"detailBand","params":\#(params),"version":\#(version)}"#
    }

    /// ADR-130: a Dehaze version this build does not render (2) unless `version` says otherwise.
    static func dehaze(_ params: String = #"{"amount":16}"#, version: String = "2") -> String {
        #"{"id":"dehaze","params":\#(params),"version":\#(version)}"#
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

    @Test("detailBand v1 decodes: typical values, both range ends, one field 0; any key order")
    func accepted() throws {
        #expect(try decode(Self.band()).operations == [.detailBand(clarity: -12, texture: 11)])
        #expect(try decode(Self.band(#"{"texture":11,"clarity":-12}"#)).operations == [.detailBand(clarity: -12, texture: 11)])
        #expect(try decode(Self.band(#"{"clarity":100,"texture":-100}"#)).operations == [.detailBand(clarity: 100, texture: -100)])
        #expect(try decode(Self.band(#"{"clarity":-100,"texture":100}"#)).operations == [.detailBand(clarity: -100, texture: 100)])
        #expect(try decode(Self.band(#"{"clarity":0,"texture":50}"#)).operations == [.detailBand(clarity: 0, texture: 50)])
        #expect(try decode(Self.band(#"{"clarity":-20,"texture":0}"#)).operations == [.detailBand(clarity: -20, texture: 0)])
        #expect(RecipeDecoder.parsedOperationVersions["detailBand"] == DetailBandV2Switch.recipeVersions,
                "ADR-095.3: versions 1 and 2 while DetailBandV2Switch is on; version 1 only while it is off")
        #expect(RecipeDecoder.parsedOperationVersions["dehaze"] == [1], "ADR-130: Dehaze version 1 only")
    }

    @Test("ADR-095.3: with DetailBandV2Switch on, version 2 decodes with the same parameters and keeps its version; off (since the merge into main), a recorded version 2 is unsupported, params unread, as before the merge")
    func versionTwo() throws {
        #expect(try decode(Self.band()).operations == [.detailBand(clarity: -12, texture: 11, version: 1)])
        guard DetailBandV2Switch.isEnabled else {
            #expect(failure(Self.band(version: "2"))?.kind == .unsupported)
            #expect(failure(Self.band(#"{"clarity":0,"texture":0}"#, version: "2"))?.kind == .unsupported, "params of an unsupported version are unread")
            #expect(failure([Self.exposure, Self.band(version: "2"), Self.tone].joined(separator: ","))?.kind == .unsupported)
            return
        }
        #expect(try decode(Self.band(version: "2")).operations == [.detailBand(clarity: -12, texture: 11, version: 2)])
        #expect(try decode(Self.band(#"{"clarity":0,"texture":50}"#, version: "2")).operations == [.detailBand(clarity: 0, texture: 50, version: 2)])
        #expect(try decode(Self.band()).operations != [.detailBand(clarity: -12, texture: 11, version: 2)], "the version is part of the operation")
        // Version 2 has exactly version 1's parameter rules.
        for params in [#"{"clarity":0,"texture":0}"#, #"{"clarity":101,"texture":0}"#, #"{"clarity":12.5,"texture":0}"#, #"{"texture":11}"#] {
            #expect(failure(Self.band(params, version: "2"))?.kind == .malformed, "\(params)")
        }
        #expect(try decode([Self.exposure, Self.band(version: "2"), Self.tone].joined(separator: ",")).operations.map(\.id)
            == ["exposure", "detailBand", "basicTone"])
        #expect(failure(Self.band(version: "2"), graph: "2")?.kind == .malformed)
    }

    @Test("The independent mirrors of DetailBandV2Switch (verifier and fixture generator) say what the Swift switch says")
    func switchMirrors() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let expected = "DETAIL_BAND_V2_ENABLED = \(DetailBandV2Switch.isEnabled ? "True" : "False")"
        for path in ["Tests/IndependentVerifier/catalog_history_checks.py", "Tests/Fixtures/recipes/make_recipe_fixtures.py"] {
            let text = try String(contentsOf: root.appending(path: path), encoding: .utf8)
            #expect(text.contains(expected), "\(path) mirrors DetailBandV2Switch.isEnabled")
        }
    }

    @Test("detailBand rejections: both 0, out of range, non-integer, wrong key set or type are malformed; a later version is unsupported")
    func rejections() {
        for params in [#"{"clarity":0,"texture":0}"#, #"{"clarity":101,"texture":0}"#, #"{"clarity":0,"texture":-101}"#,
                       #"{"clarity":12.5,"texture":0}"#, #"{"clarity":"-12","texture":11}"#, #"{"clarity":true,"texture":11}"#,
                       #"{"clarity":null,"texture":11}"#, #"{"texture":11}"#, #"{"clarity":-12,"dehaze":4,"texture":11}"#,
                       #"[-12,11]"#, #"{}"#] {
            #expect(failure(Self.band(params))?.kind == .malformed, "\(params)")
        }
        #expect(failure(Self.band(version: "3"))?.kind == .unsupported, "a later version is unsupported, never guessed")
    }

    @Test("Order, duplicates and the graph gate: after exposure, before basicTone and sharpen, once, graph 3 only")
    func orderAndGate() throws {
        let sharpen = S13RecipeDecoderTests.sharpen()
        #expect(try decode([Self.exposure, Self.band(), Self.tone, sharpen].joined(separator: ",")).operations.map(\.id)
            == ["exposure", "detailBand", "basicTone", "sharpen"])
        #expect(failure([Self.band(), Self.exposure].joined(separator: ","))?.kind == .malformed)
        #expect(failure([Self.tone, Self.band()].joined(separator: ","))?.kind == .malformed)
        #expect(failure([sharpen, Self.band()].joined(separator: ","))?.kind == .malformed)
        #expect(failure([Self.band(), Self.band()].joined(separator: ","))?.kind == .malformed)
        #expect(failure(Self.band(), graph: "2")?.kind == .malformed)
        #expect(failure(Self.band(), graph: "1")?.kind == .malformed)
    }

    @Test("A later Dehaze version is unsupported whatever its parameters (never read, never skipped); structure faults around it are malformed")
    func dehazeRefused() {
        for params in [#"{"amount":16}"#, #"{"amount":0}"#, #"{"amount":"x"}"#, #"5"#, #"{}"#] {
            let observed = failure(Self.dehaze(params))
            #expect(observed?.kind == .unsupported, "\(params)")
            #expect(observed?.description.contains("operation dehaze version 2 is not available in this build") == true)
        }
        // A recipe with Dehaze and Clarity/Texture is refused whole: never partly rendered.
        #expect(failure([Self.exposure, Self.dehaze(), Self.band()].joined(separator: ","))?.kind == .unsupported)
        // Structure wins over "unsupported" (the decoder's rule): order, duplicate, graph gate.
        #expect(failure([Self.band(), Self.dehaze()].joined(separator: ","))?.kind == .malformed)
        #expect(failure([Self.dehaze(), Self.dehaze()].joined(separator: ","))?.kind == .malformed)
        #expect(failure(Self.dehaze(), graph: "2")?.kind == .malformed)
        // A malformed detailBand after a dehaze is still reported as malformed (its parameters are read).
        #expect(failure([Self.dehaze(), Self.band(#"{"clarity":0,"texture":0}"#)].joined(separator: ","))?.kind == .malformed)
    }

    struct Golden: Decodable {
        struct Fixture: Decodable {
            let name: String
            let bytes: String
            let graphVersion: UInt32
            let detailBand: [String: Int]?
            let detailBandVersion: Int?
            let dehaze: Int?
            let parser: String
        }

        let asset: String
        let fixtures: [Fixture]
    }

    @Test("U-REC: every S14 golden recipe decodes to exactly its recorded Clarity and Texture, or is refused as recorded")
    func goldenRecipes() throws {
        let golden = try JSONDecoder().decode(Golden.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/s14-golden.json")))
        #expect(golden.fixtures.count >= 10)
        for fixture in golden.fixtures {
            do {
                let parsed = try RecipeDecoder.decode(Array(fixture.bytes.utf8), expectedAssetID: golden.asset)
                #expect(fixture.parser == "ok", "\(fixture.name) decoded but the fixture says \(fixture.parser)")
                #expect(parsed.graphVersion == fixture.graphVersion, "\(fixture.name)")
                let band = parsed.operations.first { $0.id == "detailBand" }
                if let values = fixture.detailBand {
                    #expect(band == .detailBand(clarity: values["clarity"] ?? -999, texture: values["texture"] ?? -999,
                                                version: fixture.detailBandVersion ?? -999), "\(fixture.name)")
                } else {
                    #expect(band == nil, "\(fixture.name)")
                }
                #expect(S14RecipeInvariants.violations(parsed) == 0 && S13RecipeInvariants.violations(parsed) == 0
                    && G3RecipeInvariants.violations(parsed) == 0 && S09RecipeInvariants.violations(parsed) == 0, "\(fixture.name)")
            } catch {
                #expect(((error as Any) as? ParseFailure)?.kind.rawValue == fixture.parser, "\(fixture.name)")
                #expect(fixture.dehaze != nil || (fixture.detailBandVersion == 2 && !DetailBandV2Switch.isEnabled),
                        "\(fixture.name): only the (later-version) Dehaze recipes (and, while DetailBandV2Switch is off, the version-2 ones) are refused")
            }
        }
    }

    struct SeedExpectations: Decodable {
        struct Seed: Decodable {
            let bytes: String
            let parser: String
            let codec: String
        }

        let seeds: [String: Seed]
    }

    @Test("Every S14 fuzz seed (s14-01…25) is the committed file and has its listed parser outcome")
    func seedOutcomes() throws {
        let expectations = try JSONDecoder().decode(SeedExpectations.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/s14-seed-expect.json")))
        #expect(expectations.seeds.count == 25 && expectations.seeds.keys.allSatisfy { $0.hasPrefix("s14-") }, "s14-25 follows DetailBandV2Switch")
        var outcomes: [String: Int] = [:]
        for (name, seed) in expectations.seeds.sorted(by: { $0.key < $1.key }) {
            let committed = try Data(contentsOf: S09RecipeDecoderTests.fixtureURL("fuzz-seeds/recipe/\(name)"))
            #expect(committed == Data(seed.bytes.utf8), "\(name): the seed file is the fixture's bytes")
            let observed: String
            do {
                let parsed = try RecipeDecoder.decode([UInt8](committed), expectedAssetID: Self.asset)
                observed = "ok"
                #expect(S14RecipeInvariants.violations(parsed) == 0 && G3RecipeInvariants.violations(parsed) == 0, "\(name)")
            } catch {
                observed = ((error as Any) as? ParseFailure)?.kind.rawValue ?? "other"
            }
            #expect(observed == seed.parser, "\(name)")
            outcomes[observed, default: 0] += 1
        }
        #expect(outcomes["ok", default: 0] == 4 && outcomes["malformed", default: 0] >= 15 && outcomes["unsupported", default: 0] >= 4, "\(outcomes)")
    }

    @Test("The invariant checker itself objects to what the decoder must never return")
    func invariantChecker() {
        func recipe(_ operations: [ParsedOperation], graph: UInt32 = 3) -> ParsedRecipe {
            ParsedRecipe(schemaVersion: 1, graphVersion: graph, sourceAssetID: Self.asset, providerConfig: .providerDefault(kind: "cameraRaw"),
                         operations: operations, acceptedArtifacts: [])
        }
        let band = ParsedOperation.detailBand(clarity: -12, texture: 11)
        let tone = ParsedOperation.basicTone(contrast: 12, highlights: 0, shadows: 0, whites: 0, blacks: 0)
        #expect(S14RecipeInvariants.violations(recipe([.exposure(hundredths: 37), band, tone])) == 0)
        #expect(S14RecipeInvariants.violations(recipe([band, .exposure(hundredths: 37)])) > 0, "before exposure")
        #expect(S14RecipeInvariants.violations(recipe([tone, band])) > 0, "after basicTone")
        #expect(S14RecipeInvariants.violations(recipe([band, band])) > 0, "twice")
        #expect(S14RecipeInvariants.violations(recipe([band], graph: 2)) > 0, "graph 2")
        #expect(S14RecipeInvariants.violations(recipe([.detailBand(clarity: 0, texture: 0)])) > 0, "both 0")
        #expect(S14RecipeInvariants.violations(recipe([.detailBand(clarity: 101, texture: 0)])) > 0, "range")
        #expect(S14RecipeInvariants.violations(recipe([.detailBand(clarity: -12, texture: 11, version: 2)])) == 0, "version 2")
        #expect(S14RecipeInvariants.violations(recipe([.detailBand(clarity: -12, texture: 11, version: 3)])) > 0, "version 3")
    }
}
