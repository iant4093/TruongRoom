import Foundation
import PhotoParsers
import Testing

/// The invariants of decoded `lensProfile` v1 and `lensManual` v1 operations (S17b), written without
/// the decoder's own checks; mirrored by the libFuzzer target `FuzzRecipeDecoder`.
enum S17bRecipeInvariants {
    static let flags: Set<String> = [
        "focusDistanceAssumed", "distortionOutsideCalibratedRange", "chromaticAberrationOutsideCalibratedRange", "vignettingOutsideCalibratedRange",
        "vignettingNoNearbySample", "noFocalLength", "noAperture", "unsupportedModel", "lcpConventionUnverified", "lcpSensorUnknown",
        "focalFromProfile",
    ]

    static func violations(_ parsed: ParsedRecipe) -> Int {
        var violations = 0, profiles = 0, manuals = 0, later = 0
        for operation in parsed.operations {
            switch operation {
            case .lensProfile(let lens):
                profiles += 1
                if parsed.graphVersion < 3 || manuals > 0 || later > 0 { violations += 1 }
                let scales = [lens.scales.distortion, lens.scales.tca, lens.scales.vignetting]
                if scales.contains(where: { !(0...200).contains($0) }) { violations += 1 }
                if lens.resolved != nil && lens.profile == nil { violations += 1 }
                if (lens.selectionMode == "rule") != (lens.ruleID != nil) { violations += 1 }
                if lens.selectionMode != "auto" && lens.profile == nil { violations += 1 }
                if (lens.focalMM == nil) != (lens.focalSource == "none") || (lens.fNumber == nil) != (lens.apertureSource == "none") { violations += 1 }
                if !lens.enable && lens.profile == nil && lens.resolved == nil && scales == [100, 100, 100] && lens.selectionMode == "auto"
                    && lens.focalMM == nil && lens.fNumber == nil && lens.distanceM == nil {
                    violations += 1
                }
                if let profile = lens.profile {
                    if !(0.25...4).contains(profile.calibAspect) || !(0.1...20).contains(profile.calibCrop) { violations += 1 }
                    if [profile.key, profile.name, profile.sourceVersion].contains(where: { $0.isEmpty || $0.utf8.count > 256 }) { violations += 1 }
                }
                if let resolved = lens.resolved {
                    if !(1...8).contains(resolved.orientation) || resolved.center.count != 2 { violations += 1 }
                    if resolved.flags != Array(Set(resolved.flags)).sorted() || !resolved.flags.allSatisfy(flags.contains) { violations += 1 }
                    if !(resolved.center + [resolved.imageCrop, resolved.realFocal]).allSatisfy(\.isFinite) { violations += 1 }
                    var acm: [Bool] = []
                    switch resolved.distortion {
                    case .acm(let model)?:
                        acm.append(true)
                        if model.terms.count != 5 { violations += 1 }
                    case .lensfun(let model, let terms)?:
                        acm.append(false)
                        if terms.count != ["poly3": 1, "poly5": 2, "ptlens": 3][model] { violations += 1 }
                        if model == "ptlens", terms.count == 3, 1 - terms[0] - terms[1] - terms[2] == 0 { violations += 1 }
                    case nil: break
                    }
                    switch resolved.tca {
                    case .acm(let red, let blue)?:
                        acm.append(true)
                        if red.terms.count != 5 || blue.terms.count != 5 || red.scale == nil || blue.scale == nil { violations += 1 }
                    case .lensfun(let model, let terms)?:
                        acm.append(false)
                        if terms.count != ["linear": 2, "poly3": 6][model] { violations += 1 }
                    case nil: break
                    }
                    switch resolved.vignetting {
                    case .acm(let model)?:
                        acm.append(true)
                        if model.terms.count != 3 { violations += 1 }
                    case .pa(let terms)?:
                        acm.append(false)
                        if terms.count != 3 { violations += 1 }
                    case nil: break
                    }
                    if acm.contains(true) && acm.contains(false) { violations += 1 }
                }
            case .lensManual(let distortion, let amount, let midpoint):
                manuals += 1
                if parsed.graphVersion < 3 || later > 0 { violations += 1 }
                if abs(distortion) > 100 || abs(amount) > 100 || !(0...100).contains(midpoint) { violations += 1 }
                if distortion == 0 && amount == 0 && midpoint == 50 { violations += 1 }
            case .whiteBalance, .noiseReduction:
                if profiles > 0 || manuals > 0 { violations += 1 }
            default:
                later += 1
            }
        }
        if profiles > 1 || manuals > 1 { violations += 1 }
        return violations
    }
}

/// The `lensProfile` params of a golden, decoded with JSONDecoder (independently of the strict parser).
struct S17bParserLensParams: Decodable {
    struct Reference: Decodable {
        let calibAspect: Double
        let calibCrop: Double
        let key: String
        let mountRelation: String
        let name: String
        let source: String
        let sourceVersion: String
    }

    struct Channel: Decodable {
        let focal: [Double]
        let imageCenter: [Double]
        let scale: Double
        let terms: [Double]
    }

    struct Model: Decodable {
        let model: String
        let terms: [Double]?
        let focal: [Double]?
        let imageCenter: [Double]?
        let red: Channel?
        let blue: Channel?
    }

    struct Resolution: Decodable {
        let center: [Double]
        let distortion: Model?
        let flags: [String]
        let imageCrop: Double
        let orientation: Int
        let realFocal: Double
        let tca: Model?
        let vignetting: Model?
    }

    struct Scales: Decodable {
        let distortion: Int
        let tca: Int
        let vignetting: Int
    }

    struct Selection: Decodable {
        let mode: String
        let ruleID: String?
    }

    struct Shot: Decodable {
        let apertureSource: String
        let distanceM: Double?
        let fNumber: Double?
        let focalMM: Double?
        let focalSource: String
    }

    let enable: Bool
    let profile: Reference?
    let resolved: Resolution?
    let scales: Scales
    let selection: Selection
    let shot: Shot
}

/// The S17b fixtures written by Tests/Fixtures/recipes/make_recipe_fixtures.py with json.dumps,
/// independently of the Swift decoder.
struct S17bParserGolden: Decodable {
    struct Manual: Decodable {
        struct Vignetting: Decodable {
            let amount: Int
            let midpoint: Int
        }

        let distortion: Int
        let vignetting: Vignetting
    }

    struct Recipe: Decodable {
        let name: String
        let bytes: String
        let kinds: [String]
        let lensProfile: S17bParserLensParams?
        let lensManual: Manual?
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

    static func load() throws -> S17bParserGolden {
        try JSONDecoder().decode(S17bParserGolden.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/s17b-golden.json")))
    }

    static func seeds() throws -> [String: Seed] {
        try JSONDecoder().decode(Seeds.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/s17b-seed-expect.json"))).seeds
    }
}

/// S17b parser half: `lensProfile` v1 and `lensManual` v1 from untrusted recipe bytes (the format
/// documented at the top of LensOperationParsers.swift). Exact key sets; finite bounded numbers;
/// known tokens; sorted unique flags; LCP and Lensfun models never mixed; rule mode exactly with a
/// rule ID; never every field at its default; graph 3 only; first in the canonical order.
@Suite("S17b RecipeDecoder: lensProfile v1 and lensManual v1")
struct S17bLensDecoderTests {
    static let asset = RecipeDecoderTests.asset

    func outcome(_ operations: String, graph: String = "3") -> (kind: String, reason: String?, parsed: ParsedRecipe?) {
        do {
            let parsed = try RecipeDecoder.decode(RecipeDecoderTests.recipe(operations: "[\(operations)]", graph: graph), expectedAssetID: Self.asset)
            #expect(S17bRecipeInvariants.violations(parsed) == 0 && G3RecipeInvariants.violations(parsed) == 0, "\(operations)")
            return ("ok", nil, parsed)
        } catch {
            let failure = (error as Any) as? ParseFailure
            return (failure?.kind.rawValue ?? "other", failure?.reason, nil)
        }
    }

    /// The decoded profile equals the fixture's params, field by field.
    static func matches(_ lens: ParsedLensProfile, _ params: S17bParserLensParams) -> Bool {
        guard lens.enable == params.enable else { return false }
        switch (lens.profile, params.profile) {
        case (let reference?, let expected?):
            guard reference.calibAspect == expected.calibAspect, reference.calibCrop == expected.calibCrop, reference.key == expected.key,
                  reference.mountRelation == expected.mountRelation, reference.name == expected.name, reference.source == expected.source,
                  reference.sourceVersion == expected.sourceVersion
            else { return false }
        case (nil, nil): break
        default: return false
        }
        func acm(_ model: ParsedLensProfile.ACM, focal: [Double]?, center: [Double]?, terms: [Double]?, scale: Double?) -> Bool {
            model.focal == focal && model.imageCenter == center && model.terms == terms && model.scale == scale
        }
        switch (lens.resolved, params.resolved) {
        case (let resolution?, let expected?):
            guard resolution.center == expected.center, resolution.flags == expected.flags, resolution.imageCrop == expected.imageCrop,
                  resolution.orientation == expected.orientation, resolution.realFocal == expected.realFocal
            else { return false }
            let distortion = expected.distortion
            switch resolution.distortion {
            case .lensfun(let model, let terms)?: guard model == distortion?.model, terms == distortion?.terms else { return false }
            case .acm(let model)?:
                guard distortion?.model == "acm", acm(model, focal: distortion?.focal, center: distortion?.imageCenter, terms: distortion?.terms, scale: nil)
                else { return false }
            case nil: guard distortion == nil else { return false }
            }
            let tca = expected.tca
            switch resolution.tca {
            case .lensfun(let model, let terms)?: guard model == tca?.model, terms == tca?.terms else { return false }
            case .acm(let red, let blue)?:
                guard let r = tca?.red, let b = tca?.blue, acm(red, focal: r.focal, center: r.imageCenter, terms: r.terms, scale: r.scale),
                      acm(blue, focal: b.focal, center: b.imageCenter, terms: b.terms, scale: b.scale)
                else { return false }
            case nil: guard tca == nil else { return false }
            }
            let vignetting = expected.vignetting
            switch resolution.vignetting {
            case .pa(let terms)?: guard vignetting?.model == "pa", terms == vignetting?.terms else { return false }
            case .acm(let model)?:
                guard vignetting?.model == "acm", acm(model, focal: vignetting?.focal, center: vignetting?.imageCenter, terms: vignetting?.terms, scale: nil)
                else { return false }
            case nil: guard vignetting == nil else { return false }
            }
        case (nil, nil): break
        default: return false
        }
        return lens.scales.distortion == params.scales.distortion && lens.scales.tca == params.scales.tca
            && lens.scales.vignetting == params.scales.vignetting && lens.selectionMode == params.selection.mode
            && lens.ruleID == params.selection.ruleID && lens.focalMM == params.shot.focalMM && lens.fNumber == params.shot.fNumber
            && lens.distanceM == params.shot.distanceM && lens.focalSource == params.shot.focalSource && lens.apertureSource == params.shot.apertureSource
    }

    // MARK: Fixtures

    @Test("Golden: every S17b golden recipe decodes to exactly its recorded lens operations, in the canonical order")
    func goldenRecipes() throws {
        let golden = try S17bParserGolden.load()
        #expect(golden.recipes.count >= 12 && golden.asset == Self.asset)
        for fixture in golden.recipes {
            let parsed = try RecipeDecoder.decode(Array(fixture.bytes.utf8), expectedAssetID: golden.asset)
            #expect(parsed.operations.map(\.id) == fixture.kinds, "\(fixture.name)")
            var sawProfile = false, sawManual = false
            for operation in parsed.operations {
                switch operation {
                case .lensProfile(let lens):
                    sawProfile = true
                    #expect(Self.matches(lens, try #require(fixture.lensProfile)), "\(fixture.name)")
                case .lensManual(let distortion, let amount, let midpoint):
                    sawManual = true
                    let manual = try #require(fixture.lensManual)
                    #expect(distortion == manual.distortion && amount == manual.vignetting.amount && midpoint == manual.vignetting.midpoint,
                            "\(fixture.name)")
                default:
                    break
                }
            }
            #expect(sawProfile == (fixture.lensProfile != nil) && sawManual == (fixture.lensManual != nil), "\(fixture.name)")
            #expect(S17bRecipeInvariants.violations(parsed) == 0 && G3RecipeInvariants.violations(parsed) == 0 && S09RecipeInvariants.violations(parsed) == 0)
        }
        #expect(RecipeDecoder.lensProfileKeys == ["enable", "profile", "resolved", "scales", "selection", "shot"])
        #expect(RecipeDecoder.lensResolutionFlags == S17bRecipeInvariants.flags, "the decoder's flag list is the documented one")
        #expect(RecipeDecoder.parsedOperationVersions["lensProfile"] == [1] && RecipeDecoder.parsedOperationVersions["lensManual"] == [1])
    }

    @Test("Seeds: each s17b seed's outcome is the fixture's (ok, malformed, limitExceeded or unsupported), and the file is the fixture's bytes")
    func seeds() throws {
        let seeds = try S17bParserGolden.seeds()
        #expect(seeds.count >= 45 && seeds.keys.allSatisfy { $0.hasPrefix("s17b-") })
        #expect(seeds.values.filter { $0.parser != "ok" }.count >= 25, "at least 25 rejections")
        for (name, seed) in seeds.sorted(by: { $0.key < $1.key }) {
            let committed = try Data(contentsOf: S09RecipeDecoderTests.fixtureURL("fuzz-seeds/recipe/\(name)"))
            #expect(committed == Data(seed.bytes.utf8), "\(name): the seed file is the fixture's bytes")
            let kind: String
            do {
                let parsed = try RecipeDecoder.decode([UInt8](committed), expectedAssetID: Self.asset)
                #expect(S17bRecipeInvariants.violations(parsed) == 0, "\(name)")
                kind = "ok"
            } catch {
                kind = ((error as Any) as? ParseFailure)?.kind.rawValue ?? "other"
            }
            #expect(kind == seed.parser, "\(name): \(kind) vs \(seed.parser)")
        }
    }

    // MARK: Values and rejections

    static let reference = #"{"calibAspect":1.5,"calibCrop":1.6,"key":"Synthetic|k","mountRelation":"native","name":"k","source":"lensfun","sourceVersion":"1"}"#
    static let resolved = #"{"center":[0,0],"distortion":{"model":"poly3","terms":[-0.01]},"flags":[],"imageCrop":1.6,"orientation":1,"realFocal":40,"tca":null,"vignetting":null}"#
    static let shot = #"{"apertureSource":"exif","distanceM":null,"fNumber":4,"focalMM":40,"focalSource":"exif"}"#
    static let noShot = #"{"apertureSource":"none","distanceM":null,"fNumber":null,"focalMM":null,"focalSource":"none"}"#

    static func profile(
        enable: String = "true", reference: String = Self.reference, resolved: String = Self.resolved,
        scales: String = #"{"distortion":100,"tca":100,"vignetting":100}"#, selection: String = #"{"mode":"auto","ruleID":null}"#,
        shot: String = Self.shot, version: String = "1", extra: String = ""
    ) -> String {
        #"{"id":"lensProfile","params":{"enable":\#(enable),"profile":\#(reference),"resolved":\#(resolved),"scales":\#(scales),"#
            + #""selection":\#(selection),"shot":\#(shot)\#(extra)},"version":\#(version)}"#
    }

    static func manual(_ distortion: String = "10", _ amount: String = "0", _ midpoint: String = "50", version: String = "1") -> String {
        #"{"id":"lensManual","params":{"distortion":\#(distortion),"vignetting":{"amount":\#(amount),"midpoint":\#(midpoint)}},"version":\#(version)}"#
    }

    static func withResolved(_ replacement: String, for original: String) -> String {
        Self.profile(resolved: Self.resolved.replacingOccurrences(of: original, with: replacement))
    }

    @Test("Values: every term model, the LCP form, null shot values, scales 0 and 200, a rule; lensManual's three integers")
    func values() throws {
        let plain = try #require(outcome(Self.profile()).parsed)
        guard case .lensProfile(let lens)? = plain.operations.first else {
            Issue.record("no lensProfile")
            return
        }
        #expect(lens.enable && lens.profile?.key == "Synthetic|k" && lens.resolved?.distortion == .lensfun(model: "poly3", terms: [-0.01]))
        #expect(lens.scales == (100, 100, 100) && lens.selectionMode == "auto" && lens.ruleID == nil && lens.focalMM == 40 && lens.fNumber == 4)
        for (model, terms) in [("poly5", "[-0.04,0.008]"), ("ptlens", "[-0.003,0.02,-0.001]")] {
            #expect(outcome(Self.withResolved(#"{"model":"\#(model)","terms":\#(terms)}"#, for: #"{"model":"poly3","terms":[-0.01]}"#)).kind == "ok", "\(model)")
        }
        for tca in [#"{"model":"linear","terms":[1.0004,0.9997]}"#, #"{"model":"poly3","terms":[1,1,0,0,0,0]}"#] {
            #expect(outcome(Self.withResolved(#""tca":\#(tca)"#, for: #""tca":null"#)).kind == "ok", "\(tca)")
        }
        let acm = #"{"focal":[1.7,1.7],"imageCenter":[0.5,0.5],"model":"acm","terms":[-0.1,0.1,0,0,0]}"#
        let lcp = #"{"center":[0,0],"distortion":\#(acm),"flags":["lcpConventionUnverified"],"imageCrop":1.6,"orientation":6,"realFocal":40,"#
            + #""tca":{"blue":{"focal":[1.7,1.7],"imageCenter":[0.5,0.5],"scale":0.9995,"terms":[0,0,0,0,0]},"model":"acm","#
            + #""red":{"focal":[1.7,1.7],"imageCenter":[0.5,0.5],"scale":1.0004,"terms":[0,0,0,0,0]}},"#
            + #""vignetting":{"focal":[1.7,1.7],"imageCenter":[0.5,0.5],"model":"acm","terms":[-0.9,0.35,-0.08]}}"#
        let lcpOutcome = outcome(Self.profile(resolved: lcp, selection: #"{"mode":"manual","ruleID":null}"#))
        #expect(lcpOutcome.kind == "ok", "\(lcpOutcome.reason ?? "")")
        if case .lensProfile(let parsed)? = lcpOutcome.parsed?.operations.first, case .acm(let red, let blue)? = parsed.resolved?.tca {
            #expect(red.scale == 1.0004 && blue.scale == 0.9995 && parsed.resolved?.orientation == 6)
        } else {
            Issue.record("the LCP resolution did not decode")
        }
        #expect(outcome(Self.profile(resolved: "null", shot: Self.noShot)).kind == "ok", "a profile with nothing resolved")
        #expect(outcome(Self.profile(reference: "null", resolved: "null", shot: Self.noShot)).kind == "ok", "enabled without a profile")
        #expect(outcome(Self.profile(scales: #"{"distortion":0,"tca":200,"vignetting":0}"#)).kind == "ok")
        #expect(outcome(Self.profile(selection: #"{"mode":"rule","ruleID":"rule-r7-viltrox"}"#)).kind == "ok")
        #expect(outcome(Self.profile(shot: #"{"apertureSource":"manual","distanceM":2.5,"fNumber":1.2,"focalMM":75,"focalSource":"rule"}"#)).kind == "ok")
        #expect(outcome(Self.manual("-100", "100", "0")).parsed?.operations == [.lensManual(distortion: -100, vignettingAmount: 100, vignettingMidpoint: 0)])
        #expect(outcome(Self.manual("0", "0", "70")).parsed?.operations == [.lensManual(distortion: 0, vignettingAmount: 0, vignettingMidpoint: 70)],
                "a midpoint alone is stored")
        #expect(outcome(Self.profile() + "," + Self.manual() + "," + S09RecipeDecoderTests.exposure).kind == "ok", "lensProfile, lensManual, exposure")
    }

    /// ADR-142 item 10 (A5): long-focal LCP models carry terms far beyond 1e6 (synthetic values of the size Adobe's own
    /// long-focal profiles resolve to); the bound is ±1e15; beyond it, or non-finite, is refused.
    @Test("A5: LCP terms of long-focal size (up to 1e15) decode; beyond 1e15 or non-finite are refused")
    func longFocalTerms() {
        func lcp(_ vignette: String) -> String {
            Self.profile(resolved: #"{"center":[0,0],"distortion":{"focal":[9.8,9.8],"imageCenter":[0.5,0.5],"model":"acm","terms":[-0.03,40.5,2900.25,0,0]},"#
                         + #""flags":["lcpConventionUnverified"],"imageCrop":1.6,"orientation":1,"realFocal":150,"tca":null,"#
                         + #""vignetting":{"focal":[9.8,9.8],"imageCenter":[0.5,0.5],"model":"acm","terms":\#(vignette)}}"#,
                         selection: #"{"mode":"manual","ruleID":null}"#)
        }
        let accepted = outcome(lcp("[-36.25,34400.5,-9700000.125]"))
        #expect(accepted.kind == "ok", "\(accepted.reason ?? "")")
        if case .lensProfile(let parsed)? = accepted.parsed?.operations.first, case .acm(let model)? = parsed.resolved?.vignetting {
            #expect(model.terms == [-36.25, 34400.5, -9700000.125])
        } else {
            Issue.record("the long-focal LCP resolution did not decode")
        }
        #expect(outcome(lcp("[-36.25,34400.5,1000000000000000]")).kind == "ok", "exactly 1e15")
        #expect(outcome(lcp("[-36.25,34400.5,-1000000000000001]")).kind == "malformed", "beyond -1e15")
        #expect(outcome(lcp("[-36.25,34400.5,1e400]")).kind != "ok", "an overflow to infinity")
    }

    @Test("Rejected: identity, keys, tokens, ranges, counts, flags, mixing, selection, shot, order, graph; a later version is unsupported")
    func rejected() {
        let malformed: [String] = [
            Self.profile(enable: "false", reference: "null", resolved: "null", shot: Self.noShot),
            Self.profile(reference: "null"),
            Self.profile(selection: #"{"mode":"rule","ruleID":null}"#), Self.profile(selection: #"{"mode":"manual","ruleID":"rule-a"}"#),
            Self.profile(selection: #"{"mode":"rule","ruleID":"Rule-A"}"#), Self.profile(selection: #"{"mode":"lensfun","ruleID":null}"#),
            Self.profile(reference: "null", resolved: "null", selection: #"{"mode":"manual","ruleID":null}"#, shot: Self.noShot),
            Self.withResolved(#""flags":["noAperture","focusDistanceAssumed"]"#, for: #""flags":[]"#),
            Self.withResolved(#""flags":["noAperture","noAperture"]"#, for: #""flags":[]"#),
            Self.withResolved(#""flags":["guessed"]"#, for: #""flags":[]"#),
            Self.withResolved(#""orientation":0"#, for: #""orientation":1"#), Self.withResolved(#""orientation":9"#, for: #""orientation":1"#),
            Self.withResolved(#""orientation":1.0"#, for: #""orientation":1"#),
            Self.withResolved(#""vignetting":{"focal":[1.7,1.7],"imageCenter":[0.5,0.5],"model":"acm","terms":[0,0,0]}"#, for: #""vignetting":null"#),
            Self.withResolved(#"{"model":"ptlens","terms":[0.25,0.5,0.25]}"#, for: #"{"model":"poly3","terms":[-0.01]}"#),
            Self.withResolved(#"{"model":"poly5","terms":[-0.04]}"#, for: #"{"model":"poly3","terms":[-0.01]}"#),
            Self.withResolved(#"{"model":"poly3","terms":[2000000000000000]}"#, for: #"{"model":"poly3","terms":[-0.01]}"#),
            Self.withResolved(#"{"model":"poly9","terms":[0]}"#, for: #"{"model":"poly3","terms":[-0.01]}"#),
            Self.withResolved(#""tca":{"model":"poly3","terms":[1,1,0,0,0]}"#, for: #""tca":null"#),
            Self.withResolved(#""center":[0,0,0]"#, for: #""center":[0,0]"#), Self.withResolved(#""center":[2.5,0]"#, for: #""center":[0,0]"#),
            Self.withResolved(#""realFocal":0"#, for: #""realFocal":40"#), Self.withResolved(#""imageCrop":"1.6""#, for: #""imageCrop":1.6"#),
            Self.withResolved(#","digest":"x"}"#, for: #","vignetting":null}"#),
            Self.profile(scales: #"{"distortion":201,"tca":100,"vignetting":100}"#), Self.profile(scales: #"{"distortion":100,"tca":-1,"vignetting":100}"#),
            Self.profile(scales: #"{"distortion":99.5,"tca":100,"vignetting":100}"#), Self.profile(scales: #"{"distortion":"100","tca":100,"vignetting":100}"#),
            Self.profile(scales: #"{"distortion":100,"tca":100}"#),
            Self.profile(enable: "1"), Self.profile(extra: #","upright":0"#),
            Self.profile(reference: Self.reference.replacingOccurrences(of: #""calibAspect":1.5"#, with: #""calibAspect":5"#)),
            Self.profile(reference: Self.reference.replacingOccurrences(of: #""source":"lensfun""#, with: #""source":"adobe""#)),
            Self.profile(reference: Self.reference.replacingOccurrences(of: #""key":"Synthetic|k""#, with: #""key":"""#)),
            Self.profile(reference: Self.reference.replacingOccurrences(of: #""key":"Synthetic|k""#, with: #""key":"a\u0007b""#)),
            Self.profile(reference: Self.reference.replacingOccurrences(of: #""key":"Synthetic|k""#,
                                                                         with: #""key":"\#(String(repeating: "k", count: 257))""#)),
            Self.profile(reference: Self.reference.replacingOccurrences(of: #""mountRelation":"native""#, with: #""mountRelation":"m42""#)),
            Self.profile(shot: Self.shot.replacingOccurrences(of: #""focalSource":"exif""#, with: #""focalSource":"none""#)),
            Self.profile(shot: Self.noShot.replacingOccurrences(of: #""fNumber":null"#, with: #""fNumber":4"#)),
            Self.profile(shot: Self.shot.replacingOccurrences(of: #""fNumber":4"#, with: #""fNumber":0.1"#)),
            #"{"id":"lensProfile","params":[],"version":1}"#,
            Self.manual("101"), Self.manual("0", "-101"), Self.manual("10", "0", "-1"), Self.manual("10", "0", "101"), Self.manual("0", "0", "50"),
            Self.manual("1.5"), Self.manual(#""10""#),
            #"{"id":"lensManual","params":{"distortion":10},"version":1}"#,
            #"{"id":"lensManual","params":{"distortion":10,"vignetting":{"amount":0,"midpoint":50},"x":1},"version":1}"#,
            Self.profile() + "," + Self.profile(enable: "false"), Self.manual() + "," + Self.profile(),
            S09RecipeDecoderTests.exposure + "," + Self.profile(), S09RecipeDecoderTests.exposure + "," + Self.manual(),
        ]
        for operations in malformed {
            #expect(outcome(operations).kind == "malformed", "\(operations)")
        }
        #expect(outcome(Self.profile(), graph: "2").kind == "malformed" && outcome(Self.manual(), graph: "1").kind == "malformed")
        #expect(outcome(Self.withResolved(#""realFocal":1e400"#, for: #""realFocal":40"#)).kind == "limitExceeded")
        #expect(outcome(Self.profile(version: "2")).kind == "unsupported" && outcome(Self.manual(version: "2")).kind == "unsupported")
        // A malformed lens operation wins over a later unsupported one.
        // S18a made cameraLook available: the later unsupported kind used here is dehaze.
        #expect(outcome(Self.manual("101") + #",{"id":"dehaze","params":{},"version":2}"#).kind == "malformed")
        #expect(outcome(Self.manual() + #",{"id":"dehaze","params":{},"version":2}"#).reason == "operation dehaze version 2 is not available in this build")
    }

    @Test("Seeded mutation: no accepted mutant breaks the lens invariants (3,000 byte mutations of the goldens)")
    func mutation() throws {
        let golden = try S17bParserGolden.load()
        var state: UInt64 = 0x5_17B0_0001
        func next() -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(state >> 33)
        }
        var accepted = 0
        for index in 0..<3000 {
            var bytes = Array(golden.recipes[index % golden.recipes.count].bytes.utf8)
            let position = next() % bytes.count
            switch next() % 3 {
            case 0: bytes[position] = UInt8(next() % 256)
            case 1: bytes.remove(at: position)
            default: bytes.insert(Array("0123456789.-e,{}[]\"n".utf8)[next() % 20], at: position)
            }
            if let parsed = try? RecipeDecoder.decode(bytes, expectedAssetID: Self.asset) {
                accepted += 1
                #expect(S17bRecipeInvariants.violations(parsed) == 0 && G3RecipeInvariants.violations(parsed) == 0)
            }
        }
        #expect(accepted < 3000)
    }
}
