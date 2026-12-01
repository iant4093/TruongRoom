import Foundation
import PhotoParsers
import Testing

/// The invariants of a decoded `perspective` v1 operation (S16b), written without the decoder's
/// own checks; mirrored by the libFuzzer target `FuzzRecipeDecoder`.
enum S16bRecipeInvariants {
    static func violations(_ parsed: ParsedRecipe) -> Int {
        var violations = 0, perspectives = 0, cropSeen = false
        for operation in parsed.operations {
            if case .crop = operation { cropSeen = true }
            guard case .perspective(let p) = operation else { continue }
            perspectives += 1
            if parsed.graphVersion < 3 || cropSeen { violations += 1 }
            if [p.vertical, p.horizontal, p.aspect, p.rotateTenths].contains(where: { abs($0) > 100 }) { violations += 1 }
            if !(50...150).contains(p.scale) || abs(p.xTenths) > 1000 || abs(p.yTenths) > 1000 { violations += 1 }
            if p.vertical == 0 && p.horizontal == 0 && p.rotateTenths == 0 && p.aspect == 0 && p.scale == 100 && p.xTenths == 0 && p.yTenths == 0 {
                violations += 1
            }
        }
        if perspectives > 1 { violations += 1 }
        return violations
    }
}

/// The S16b fixtures written by Tests/Fixtures/recipes/make_recipe_fixtures.py, independently of the Swift decoder.
struct S16bParserGolden: Decodable {
    struct Values: Decodable {
        let vertical: Int
        let horizontal: Int
        let rotateTenths: Int
        let aspect: Int
        let scale: Int
        let xTenths: Int
        let yTenths: Int
        /// ADR-099.3: the operation version the recipe recorded.
        let version: Int

        var parsed: ParsedPerspective {
            ParsedPerspective(vertical: vertical, horizontal: horizontal, rotateTenths: rotateTenths, aspect: aspect, scale: scale, xTenths: xTenths,
                              yTenths: yTenths, version: version)
        }
    }

    struct Recipe: Decodable {
        let name: String
        let bytes: String
        let perspective: Values
        let exposureHundredths: Int
        let withTone: Bool
        let withCrop: Bool
    }

    struct Seed: Decodable {
        let bytes: String
        let parser: String
    }

    struct Seeds: Decodable {
        let seeds: [String: Seed]
    }

    let asset: String
    let recipes: [Recipe]

    static func load() throws -> S16bParserGolden {
        try JSONDecoder().decode(S16bParserGolden.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/s16b-golden.json")))
    }

    static func seeds() throws -> [String: Seed] {
        try JSONDecoder().decode(Seeds.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/s16b-seed-expect.json"))).seeds
    }
}

/// S16b parser half: `perspective` v1 from untrusted recipe bytes. Exactly seven keys; integer
/// Vertical, Horizontal, Aspect (±100) and Scale (50…150); Rotate (±10°), X and Y (±100) exact
/// tenths; never every field at its default; graph 3 only; before `crop`.
@Suite("S16b RecipeDecoder: perspective v1")
struct S16bPerspectiveDecoderTests {
    static let asset = RecipeDecoderTests.asset

    static func perspective(
        aspect: String = "0", horizontal: String = "0", rotate: String = "0", scale: String = "100", vertical: String = "5", x: String = "0",
        y: String = "0", version: String = "1", extra: String = ""
    ) -> String {
        #"{"id":"perspective","params":{"aspect":\#(aspect),"horizontal":\#(horizontal),"rotate":\#(rotate),"scale":\#(scale),"#
            + #""vertical":\#(vertical),"x":\#(x),"y":\#(y)\#(extra)},"version":\#(version)}"#
    }

    func outcome(_ operations: String, graph: String = "3") -> (kind: String, reason: String?, perspective: ParsedPerspective?) {
        do {
            let parsed = try RecipeDecoder.decode(RecipeDecoderTests.recipe(operations: "[\(operations)]", graph: graph), expectedAssetID: Self.asset)
            var found: ParsedPerspective?
            for case .perspective(let value) in parsed.operations { found = value }
            #expect(S16bRecipeInvariants.violations(parsed) == 0 && G3RecipeInvariants.violations(parsed) == 0, "\(operations)")
            return ("ok", nil, found)
        } catch {
            let failure = (error as Any) as? ParseFailure
            return (failure?.kind.rawValue ?? "other", failure?.reason, nil)
        }
    }

    @Test("Golden: every S16b golden recipe decodes to exactly its recorded perspective, in the canonical order")
    func goldenRecipes() throws {
        let golden = try S16bParserGolden.load()
        #expect(golden.recipes.count >= 7 && golden.asset == Self.asset)
        for fixture in golden.recipes {
            let parsed = try RecipeDecoder.decode(Array(fixture.bytes.utf8), expectedAssetID: golden.asset)
            let perspectives = parsed.operations.compactMap { operation -> ParsedPerspective? in
                if case .perspective(let value) = operation { return value }
                return nil
            }
            #expect(perspectives == [fixture.perspective.parsed], "\(fixture.name)")
            #expect(parsed.operations.count == 1 + (fixture.exposureHundredths != 0 ? 1 : 0) + (fixture.withTone ? 1 : 0) + (fixture.withCrop ? 1 : 0))
            var cropIsLast = false
            if case .crop? = parsed.operations.last { cropIsLast = true }
            #expect(cropIsLast == fixture.withCrop, "\(fixture.name): crop, when present, is last")
            #expect(S16bRecipeInvariants.violations(parsed) == 0 && G3RecipeInvariants.violations(parsed) == 0)
        }
        #expect(RecipeDecoder.perspectiveKeys == ["aspect", "horizontal", "rotate", "scale", "vertical", "x", "y"])
    }

    @Test("Seeds: each s16b seed's outcome is the fixture's (ok, malformed, limitExceeded or unsupported)")
    func seeds() throws {
        let seeds = try S16bParserGolden.seeds()
        #expect(seeds.count >= 21 && seeds.keys.allSatisfy { $0.hasPrefix("s16b-") })
        for (name, seed) in seeds.sorted(by: { $0.key < $1.key }) {
            let kind: String
            do {
                let parsed = try RecipeDecoder.decode(Array(seed.bytes.utf8), expectedAssetID: Self.asset)
                #expect(S16bRecipeInvariants.violations(parsed) == 0, "\(name)")
                kind = "ok"
            } catch {
                kind = ((error as Any) as? ParseFailure)?.kind.rawValue ?? "other"
            }
            #expect(kind == seed.parser, "\(name): \(kind) vs \(seed.parser)")
        }
    }

    @Test("Values: tenths for rotate, x, y; integers elsewhere; exact ranges")
    func values() {
        let all = outcome(Self.perspective(aspect: "-100", horizontal: "100", rotate: "-10", scale: "50", vertical: "-100", x: "100", y: "-0.1"))
        #expect(all.kind == "ok" && all.perspective == ParsedPerspective(vertical: -100, horizontal: 100, rotateTenths: -100, aspect: -100, scale: 50,
                                                                          xTenths: 1000, yTenths: -1))
        #expect(outcome(Self.perspective(rotate: "0.3")).perspective?.rotateTenths == 3, "0.3 is the binary64 nearest 3/10")
        #expect(outcome(Self.perspective(vertical: "0", x: "12.5")).perspective?.xTenths == 125)
        #expect(outcome(Self.perspective(scale: "150", vertical: "0")).perspective?.scale == 150)
    }

    @Test("Rejected: ranges, fractions, keys, identity, graph 2, twice, after crop; a later version is unsupported")
    func rejected() {
        for operations in [
            Self.perspective(vertical: "101"), Self.perspective(vertical: "1.5"), Self.perspective(horizontal: "-101"),
            Self.perspective(aspect: "0.5"), Self.perspective(scale: "49"), Self.perspective(scale: "151"), Self.perspective(scale: "100.5"),
            Self.perspective(rotate: "10.1"), Self.perspective(rotate: "0.25"), Self.perspective(x: "-100.1"), Self.perspective(y: "0.05"),
            Self.perspective(vertical: #""5""#), Self.perspective(rotate: "true"), Self.perspective(vertical: "0"),
            Self.perspective(extra: #","upright":1"#),
            #"{"id":"perspective","params":{"aspect":0,"horizontal":0,"rotate":0,"scale":100,"vertical":5,"x":0},"version":1}"#,
            #"{"id":"perspective","params":[5],"version":1}"#,
            Self.perspective() + "," + Self.perspective(vertical: "6"),
            S16CropDecoderTests.crop() + "," + Self.perspective(),
        ] {
            #expect(outcome(operations).kind == "malformed", "\(operations)")
        }
        #expect(outcome(Self.perspective(), graph: "2").kind == "malformed")
        // ADR-099.3: version 2 (OP-PERSPECTIVE-2) decodes with the same parameters; version 3 is a later version.
        #expect(outcome(Self.perspective(version: "3")).kind == "unsupported")
        let v2 = outcome(Self.perspective(rotate: "5", vertical: "0", version: "2"))
        #expect(v2.kind == "ok" && v2.perspective?.version == 2 && v2.perspective?.rotateTenths == 50)
        #expect(outcome(Self.perspective(vertical: "-5")).perspective?.version == 1)
        #expect(outcome(Self.perspective() + "," + S16CropDecoderTests.crop()).kind == "ok", "perspective before crop")
    }

    @Test("Seeded mutation: no accepted mutant breaks the perspective invariants (2,000 byte mutations of the goldens)")
    func mutation() throws {
        let golden = try S16bParserGolden.load()
        var state: UInt64 = 0x5_16B0_0001
        func next() -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(state >> 33)
        }
        var accepted = 0
        for index in 0..<2000 {
            var bytes = Array(golden.recipes[index % golden.recipes.count].bytes.utf8)
            let position = next() % bytes.count
            switch next() % 3 {
            case 0: bytes[position] = UInt8(next() % 256)
            case 1: bytes.remove(at: position)
            default: bytes.insert(Array("0123456789.-e,{}\"".utf8)[next() % 17], at: position)
            }
            if let parsed = try? RecipeDecoder.decode(bytes, expectedAssetID: Self.asset) {
                accepted += 1
                #expect(S16bRecipeInvariants.violations(parsed) == 0 && G3RecipeInvariants.violations(parsed) == 0)
            }
        }
        #expect(accepted < 2000)
    }
}
