import Foundation
@testable import PhotoParsers
import Testing

/// S17b: the strict readers of the app-wide lens files — `LensRules.json` (LensRulesDocumentParser)
/// and `LensProfiles/index.json` (ImportedLensIndexParser). Every committed seed's outcome comes
/// from its folder's expect.json; the limits are checked at and past their bounds; 5,000 seeded
/// mutations per reader must each end in a value that keeps the format's invariants or a typed
/// ``ParseFailure``. Engine: seeded mutation (macOS); libFuzzer runs on Linux (`FuzzLensRules`,
/// `FuzzLensIndex` in `.github/workflows/fuzz-parsers.yml`).
@Suite("S17b lens rules and imported-profile index readers", .serialized)
struct S17bLensDocumentsTests {
    static let hashA = "1026c31ecec0ea81eaa39e5c61416a77949ade561d98cb6af86dbff2b90855e0"

    static func seedFolder(_ folder: String) -> URL {
        S17Fixtures.repositoryRoot.appending(path: "Tests/Fixtures/fuzz-seeds/\(folder)", directoryHint: .isDirectory)
    }

    static func expectations(_ folder: String) throws -> [String: String] {
        let data = try Data(contentsOf: seedFolder(folder).appending(path: "expect.json"))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: String])
    }

    /// "ok", or the failure kind's raw value.
    static func outcome(_ body: () throws(ParseFailure) -> Void) -> String {
        S17Fixtures.failure(body)?.kind.rawValue ?? "ok"
    }

    // MARK: LensRules.json

    @Test("Every lens-rules seed ends as its expect.json says (accepted, malformed, unsupported or integrity)")
    func rulesSeeds() throws {
        let expected = try Self.expectations("lens-rules")
        #expect(expected.count >= 14)
        for (name, wanted) in expected.sorted(by: { $0.key < $1.key }) {
            let bytes = try S17Fixtures.seed("lens-rules", name)
            let got = Self.outcome { () throws(ParseFailure) in _ = try LensRulesDocumentParser.parse(bytes) }
            #expect(got == wanted, "\(name): \(got), expected \(wanted)")
        }
    }

    @Test("The canonical Viltrox-style rule reads back every field; the pretty unsorted file is accepted with the same meaning")
    func rulesValues() throws {
        let book = try LensRulesDocumentParser.parse(try S17Fixtures.seed("lens-rules", "02-viltrox-no-lens-data.json"))
        try #require(book.rules.count == 1)
        let rule = book.rules[0]
        #expect(rule.id == "rule-viltrox-75" && rule.name == "Viltrox 75mm F1.2 on R7" && rule.enable && rule.version == 1)
        #expect(rule.cameraMake == "Canon" && rule.cameraModel == "Canon EOS R7" && rule.lens == .noLensData)
        #expect(rule.assignment == ParsedLensRuleAssignment(
            profileKey: "userLCP|" + Self.hashA, profileSource: "userLCP", profileVersion: Self.hashA, focalMM: 75, defaultFNumber: 1.2, defaultDistanceM: nil
        ))
        #expect(rule.distortionScale == 100 && rule.tcaScale == 100 && rule.vignettingScale == 100)

        let two = try LensRulesDocumentParser.parse(try S17Fixtures.seed("lens-rules", "03-two-rules-exact-unicode.json"))
        #expect(two.rules.map(\.id) == ["rule-viltrox-75", "rule-2"], "order is kept (the first match wins)")
        let exact = two.rules[1]
        #expect(exact.lens == .exactModel("Testlens 35mm F2") && !exact.enable && exact.version == 1_000_000)
        #expect(exact.name == "Objectif d\u{e9}mo \u{2014} 35 mm")
        #expect(exact.assignment.defaultFNumber == nil && exact.assignment.defaultDistanceM == 3.5 && exact.assignment.focalMM == 35.5)
        #expect(exact.distortionScale == 0 && exact.tcaScale == 200 && exact.vignettingScale == 57)

        let pretty = try LensRulesDocumentParser.parse(try S17Fixtures.seed("lens-rules", "04-pretty-unsorted.json"))
        #expect(pretty.rules.first?.lens == .exactModel("Lens X") && pretty.rules.first?.assignment.defaultDistanceM == 100)
    }

    @Test("Rules: 200 accepted, 201 a limit failure; over 512 KiB a limit failure before parsing; not an object, a fraction for an integer, a missing key and a control character in a name are malformed")
    func rulesLimits() throws {
        func book(_ count: Int) -> [UInt8] {
            let rules = (1...count).map { index in
                #"{"assignment":{"defaultDistanceM":null,"defaultFNumber":null,"focalMM":50,"profileKey":"k","profileSource":"lensfun","profileVersion":"v"},"enable":true,"id":"rule-\#(index)","match":{"cameraMake":"M","cameraModel":"C","lens":{"kind":"noLensData"}},"name":"R\#(index)","scales":{"distortion":100,"tca":100,"vignetting":100},"version":1}"#
            }
            return Array((#"{"formatVersion":1,"rules":["# + rules.joined(separator: ",") + "]}").utf8)
        }
        #expect(try LensRulesDocumentParser.parse(book(200)).rules.count == 200)
        #expect(Self.outcome { () throws(ParseFailure) in _ = try LensRulesDocumentParser.parse(book(201)) } == "limitExceeded")
        let huge = [UInt8](repeating: 0x20, count: LensRulesDocumentParser.maximumBytes + 1)
        #expect(Self.outcome { () throws(ParseFailure) in _ = try LensRulesDocumentParser.parse(huge) } == "limitExceeded")
        let viltrox = String(decoding: try S17Fixtures.seed("lens-rules", "02-viltrox-no-lens-data.json"), as: UTF8.self)
        for (label, text) in [
            ("array root", "[]"),
            ("version as fraction", viltrox.replacingOccurrences(of: #""version":1}"#, with: #""version":1.0}"#)),
            ("scale as fraction", viltrox.replacingOccurrences(of: #""tca":100"#, with: #""tca":100.5"#)),
            ("missing enable", viltrox.replacingOccurrences(of: #""enable":true,"#, with: "")),
            ("control character in name", viltrox.replacingOccurrences(of: "Viltrox 75mm F1.2 on R7", with: #"Viltrox\u0009"#)),
            ("blank name", viltrox.replacingOccurrences(of: "Viltrox 75mm F1.2 on R7", with: "   ")),
            ("aperture out of range", viltrox.replacingOccurrences(of: #""defaultFNumber":1.2"#, with: #""defaultFNumber":0.4"#)),
            ("noLensData with a model", viltrox.replacingOccurrences(of: #"{"kind":"noLensData"}"#, with: #"{"kind":"noLensData","model":"x"}"#)),
            ("empty profile key", viltrox.replacingOccurrences(of: #""profileKey":"userLCP|\#(Self.hashA)""#, with: #""profileKey":"""#)),
            ("version zero", viltrox.replacingOccurrences(of: #""version":1}"#, with: #""version":0}"#)),
            ("trailing bytes", viltrox + " x"),
        ] {
            #expect(text != viltrox, "\(label): the substitution applied")
            #expect(Self.outcome { () throws(ParseFailure) in _ = try LensRulesDocumentParser.parse(Array(text.utf8)) } == "malformed", "\(label)")
        }
        #expect(Self.outcome { () throws(ParseFailure) in _ = try LensRulesDocumentParser.parse(Array(#"{"formatVersion":0,"rules":[]}"#.utf8)) } == "malformed")
    }

    // MARK: index.json

    @Test("Every lens-index seed ends as its expect.json says")
    func indexSeeds() throws {
        let expected = try Self.expectations("lens-index")
        #expect(expected.count >= 11)
        for (name, wanted) in expected.sorted(by: { $0.key < $1.key }) {
            let bytes = try S17Fixtures.seed("lens-index", name)
            let got = Self.outcome { () throws(ParseFailure) in _ = try ImportedLensIndexParser.parse(bytes) }
            #expect(got == wanted, "\(name): \(got), expected \(wanted)")
        }
    }

    @Test("The index reads back every field, a null camera model and Unicode names")
    func indexValues() throws {
        let index = try ImportedLensIndexParser.parse(try S17Fixtures.seed("lens-index", "02-two-profiles.json"))
        #expect(index.profiles == [
            ParsedImportedLensEntry(
                sha256: Self.hashA, lensName: "Viltrox 75mm F1.2 XF", displayName: "Viltrox 75mm F1.2 XF (synthetic)", cameraMake: "Fujifilm",
                cameraModel: "X-T3", subProfileCount: 14, importedAt: 1_790_000_000, sourceFileName: "synthetic-other-mount-75mm.lcp"
            ),
            ParsedImportedLensEntry(
                sha256: String(repeating: "ab", count: 32), lensName: "Testlens 24-70mm", displayName: "Testlens 24-70mm", cameraMake: "Canon",
                cameraModel: nil, subProfileCount: 24, importedAt: 1_790_000_100, sourceFileName: "native zoom.LCP"
            ),
        ])
        let unicode = try ImportedLensIndexParser.parse(try S17Fixtures.seed("lens-index", "03-pretty-unicode.json"))
        #expect(unicode.profiles.first?.sourceFileName == "\u{e9}t\u{e9}.lcp" && unicode.profiles.first?.importedAt == 0)
    }

    @Test("Index: 5,000 entries accepted, 5,001 a limit failure; over 4 MiB a limit failure before parsing; long text and an absolute path are malformed")
    func indexLimits() throws {
        func index(_ count: Int, fileName: String = "f.lcp", lens: String = "L") -> [UInt8] {
            let entries = (0..<count).map { number in
                let hash = String(repeating: "0", count: 64 - String(number, radix: 16).count) + String(number, radix: 16)
                return #"{"cameraMake":"M","cameraModel":null,"displayName":"D","importedAt":1,"lensName":"\#(lens)","sha256":"\#(hash)","sourceFileName":"\#(fileName)","subProfileCount":1}"#
            }
            return Array((#"{"formatVersion":1,"profiles":["# + entries.joined(separator: ",") + "]}").utf8)
        }
        #expect(try ImportedLensIndexParser.parse(index(5_000)).profiles.count == 5_000)
        #expect(Self.outcome { () throws(ParseFailure) in _ = try ImportedLensIndexParser.parse(index(5_001)) } == "limitExceeded")
        let huge = [UInt8](repeating: 0x20, count: ImportedLensIndexParser.maximumBytes + 1)
        #expect(Self.outcome { () throws(ParseFailure) in _ = try ImportedLensIndexParser.parse(huge) } == "limitExceeded")
        #expect(Self.outcome { () throws(ParseFailure) in _ = try ImportedLensIndexParser.parse(index(1, lens: String(repeating: "x", count: 257))) } == "malformed")
        #expect(try ImportedLensIndexParser.parse(index(1, lens: String(repeating: "x", count: 256))).profiles.count == 1)
        #expect(Self.outcome { () throws(ParseFailure) in _ = try ImportedLensIndexParser.parse(index(1, fileName: "/Volumes/x.lcp")) } == "malformed")
        #expect(Self.outcome { () throws(ParseFailure) in _ = try ImportedLensIndexParser.parse(index(1, fileName: "")) } == "malformed")
    }

    // MARK: Mutations

    static let iterations = 5_000
    static let budget: Duration = .seconds(60)

    struct Tally: CustomStringConvertible {
        var iterations = 0
        var accepted = 0
        var rejected: [ParseFailure.Kind: Int] = [:]
        var slow = 0
        var violations = 0
        var description: String {
            "iterations=\(iterations) accepted=\(accepted) rejected=\(rejected.map { "\($0.key.rawValue):\($0.value)" }.sorted()) slowOver1s=\(slow) "
                + "violations=\(violations) engine=seededMutation(macOS)"
        }
    }

    /// `body` returns nil when the input was accepted and kept the invariants, the typed failure
    /// otherwise; `invariant` is false when an accepted value broke one.
    static func run(seed: UInt64, corpus: [[UInt8]], _ body: ([UInt8]) -> (failure: ParseFailure?, invariant: Bool)) -> Tally {
        var rng = SplitMix64(seed: seed)
        var tally = Tally()
        let clock = ContinuousClock()
        let start = clock.now
        while tally.iterations < iterations, clock.now - start < budget {
            let base = corpus[Int(rng.next() % UInt64(corpus.count))]
            let input = rng.next() % 50 == 0
                ? (0..<Int(rng.next() % 512)).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
                : ParserMutationTests.mutate(base, others: corpus, rng: &rng)
            let before = clock.now
            let result = body(input)
            if let failure = result.failure {
                tally.rejected[failure.kind, default: 0] += 1
            } else {
                tally.accepted += 1
            }
            if !result.invariant { tally.violations += 1 }
            if clock.now - before > .seconds(1) { tally.slow += 1 }
            tally.iterations += 1
        }
        return tally
    }

    static func check(_ name: String, _ tally: Tally) {
        print("S17b-mutation \(name) \(tally)")
        #expect(tally.iterations == iterations, "\(tally)")
        #expect(tally.violations == 0 && tally.slow == 0, "\(tally)")
        #expect(tally.accepted > 0 && tally.rejected.values.reduce(0, +) > 0, "the mutations reach both outcomes: \(tally)")
    }

    @Test("Lens rules: 5,000 seeded mutations end in a rule book that keeps its invariants or a typed failure")
    func rulesMutations() throws {
        let corpus = ParserMutationTests.seeds("lens-rules")
        try #require(corpus.count >= 10)
        let tally = Self.run(seed: 0x5EED_17B1, corpus: corpus) { input in
            do throws(ParseFailure) {
                let book = try LensRulesDocumentParser.parse(input)
                var ok = book.rules.count <= 200 && Set(book.rules.map(\.id)).count == book.rules.count
                for rule in book.rules {
                    ok = ok && LensRulesDocumentParser.isRuleID(rule.id) && LensRulesDocumentParser.isRuleName(rule.name)
                        && LensRulesDocumentParser.profileSources.contains(rule.assignment.profileSource)
                        && LensRulesDocumentParser.focalRange.contains(rule.assignment.focalMM)
                        && [rule.distortionScale, rule.tcaScale, rule.vignettingScale].allSatisfy { (0...200).contains($0) }
                        && (1...1_000_000).contains(rule.version)
                }
                return (nil, ok)
            } catch {
                return (error, true)
            }
        }
        Self.check("LensRulesDocumentParser", tally)
    }

    @Test("Imported-profile index: 5,000 seeded mutations end in an index that keeps its invariants or a typed failure")
    func indexMutations() throws {
        let corpus = ParserMutationTests.seeds("lens-index")
        try #require(corpus.count >= 8)
        let tally = Self.run(seed: 0x5EED_17B2, corpus: corpus) { input in
            do throws(ParseFailure) {
                let index = try ImportedLensIndexParser.parse(input)
                var ok = index.profiles.count <= 5_000 && Set(index.profiles.map(\.sha256)).count == index.profiles.count
                for entry in index.profiles {
                    ok = ok && PresetLibraryManifestParser.isLowercaseHex64(entry.sha256) && !entry.sourceFileName.isEmpty
                        && !entry.sourceFileName.contains("/") && (1...500).contains(entry.subProfileCount) && entry.importedAt >= 0
                }
                return (nil, ok)
            } catch {
                return (error, true)
            }
        }
        Self.check("ImportedLensIndexParser", tally)
    }
}
