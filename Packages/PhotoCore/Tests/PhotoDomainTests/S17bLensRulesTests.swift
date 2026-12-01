import Foundation
import PhotoDomain
import Testing

/// S17b (S17 brief section 9; ADR-031 item 2, ADR-054 item 4): app-wide lens rules — matching,
/// validation and the canonical bytes of `LensRules.json` and `LensProfiles/index.json`.
@Suite("S17b lens rules")
struct S17bLensRulesTests {
    static let hashA = "1026c31ecec0ea81eaa39e5c61416a77949ade561d98cb6af86dbff2b90855e0"

    static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    static func seed(_ folder: String, _ name: String) throws -> Data {
        try Data(contentsOf: repositoryRoot.appending(path: "Tests/Fixtures/fuzz-seeds/\(folder)/\(name)", directoryHint: .notDirectory))
    }

    func shot(make: String? = "Canon", model: String? = "Canon EOS R7", lens: String?) -> LensShotIdentity {
        LensShotIdentity(cameraMake: make, cameraModel: model, lensModel: lens, focalLength: nil, fNumber: nil, imageWidth: 6960, imageHeight: 4640)
    }

    /// The Viltrox 75mm F1.2 rule of S17 brief section 9: Canon EOS R7 + no lens data → the user's
    /// imported LCP at 75 mm, f/1.2 by default.
    static func viltrox() throws -> LensRule {
        try LensRule(
            id: "rule-viltrox-75", name: "Viltrox 75mm F1.2 on R7",
            match: try LensRuleMatch(cameraMake: "Canon", cameraModel: "Canon EOS R7", lens: .noLensData),
            assignment: try LensRuleAssignment(
                profileKey: "userLCP|" + hashA, profileSource: .userLCP, profileVersion: hashA, focalMM: 75, defaultFNumber: 1.2
            )
        )
    }

    static func exact(id: String = "rule-rf50", lens: String = "RF50mm F1.8 STM") throws -> LensRule {
        try LensRule(
            id: id, name: "RF 50",
            match: try LensRuleMatch(cameraMake: "Canon", cameraModel: "Canon EOS R7", lens: .exactModel(lens)),
            assignment: try LensRuleAssignment(profileKey: "k", profileSource: .lensfun, profileVersion: "bbd4332a", focalMM: 50, defaultFNumber: nil)
        )
    }

    @Test("Camera make and model match case- and white-space-insensitively; noLensData matches only an empty lens name")
    func noLensData() throws {
        let rule = try Self.viltrox()
        for (make, model) in [("Canon", "Canon EOS R7"), (" canon ", "CANON   eos\tR7"), ("CANON", " Canon EOS R7 ")] {
            #expect(rule.match.matches(shot(make: make, model: model, lens: nil)), "\(make) / \(model)")
        }
        #expect(rule.match.matches(shot(lens: "")) && rule.match.matches(shot(lens: "   ")), "a blank lens name is no lens data")
        #expect(!rule.match.matches(shot(lens: "RF50mm F1.8 STM")), "a lens with a name is never the manual lens")
        #expect(!rule.match.matches(shot(make: "Canon", model: "Canon EOS R10", lens: nil)))
        #expect(!rule.match.matches(shot(make: "Fujifilm", model: "Canon EOS R7", lens: nil)))
        #expect(!rule.match.matches(shot(make: nil, model: "Canon EOS R7", lens: nil)) && !rule.match.matches(shot(make: "Canon", model: nil, lens: nil)))
        #expect(!rule.match.matches(shot(model: "Canon EOS R7 II", lens: nil)), "never a near name")
    }

    @Test("An exact-model rule matches the lens name case- and space-insensitively, never a missing or different name")
    func exactModel() throws {
        let rule = try Self.exact()
        #expect(rule.match.matches(shot(lens: "RF50mm F1.8 STM")))
        #expect(rule.match.matches(shot(lens: " rf50mm  f1.8 stm ")))
        #expect(!rule.match.matches(shot(lens: nil)) && !rule.match.matches(shot(lens: "")))
        #expect(!rule.match.matches(shot(lens: "RF50mm F1.8")) && !rule.match.matches(shot(lens: "RF 50mm F1.8 STM")))
    }

    @Test("The first matching rule wins; rules are found by ID; an empty book matches nothing")
    func firstWins() throws {
        let second = try LensRule(
            id: "rule-second", name: "Second",
            match: try LensRuleMatch(cameraMake: "CANON", cameraModel: "canon eos r7", lens: .noLensData),
            assignment: try LensRuleAssignment(profileKey: "k", profileSource: .lensfun, profileVersion: "v", focalMM: 28, defaultFNumber: 2.8)
        )
        let book = try LensRules(rules: [try Self.exact(), try Self.viltrox(), second])
        #expect(book.rule(for: shot(lens: nil))?.id == "rule-viltrox-75")
        #expect(try LensRules(rules: [second, try Self.viltrox()]).rule(for: shot(lens: nil))?.id == "rule-second")
        #expect(book.rule(for: shot(lens: "RF50mm F1.8 STM"))?.id == "rule-rf50")
        #expect(book.rule(for: shot(lens: "EF 85mm")) == nil)
        #expect(book.rule(id: "rule-second") == second && book.rule(id: "rule-none") == nil)
        #expect(LensRules.empty.rule(for: shot(lens: nil)) == nil && LensRules.empty.rules.isEmpty)
    }

    @Test("Validation: ID form, name, camera text, profile reference, focal, aperture, distance, scales, version, duplicates and the 200-rule bound")
    func validation() throws {
        let match = try LensRuleMatch(cameraMake: "Canon", cameraModel: "Canon EOS R7", lens: .noLensData)
        let assignment = try LensRuleAssignment(profileKey: "k", profileSource: .lensfun, profileVersion: "v", focalMM: 50, defaultFNumber: nil)
        for id in ["rule-", "Rule-a", "rule-A", "rule_a", "rules", "rule-a b", "rule-" + String(repeating: "a", count: 49)] {
            #expect(throws: PhotoError.self, "\(id)") { try LensRule(id: id, name: "N", match: match, assignment: assignment) }
        }
        _ = try LensRule(id: "rule-" + String(repeating: "a", count: 48), name: "N", match: match, assignment: assignment)
        for name in ["", "   ", "a\tb", String(repeating: "n", count: 257)] {
            #expect(throws: PhotoError.self) { try LensRule(id: "rule-a", name: name, match: match, assignment: assignment) }
        }
        #expect(throws: PhotoError.self) { try LensRule(id: "rule-a", name: "N", match: match, assignment: assignment, version: 0) }
        #expect(throws: PhotoError.self) { try LensRule(id: "rule-a", name: "N", match: match, assignment: assignment, version: 1_000_001) }
        #expect(throws: PhotoError.self) { try LensRuleMatch(cameraMake: " ", cameraModel: "M", lens: .noLensData) }
        #expect(throws: PhotoError.self) { try LensRuleMatch(cameraMake: "M", cameraModel: "", lens: .noLensData) }
        #expect(throws: PhotoError.self) { try LensRuleMatch(cameraMake: "M", cameraModel: "C", lens: .exactModel("  ")) }
        #expect(throws: PhotoError.self) { try LensRuleMatch(cameraMake: String(repeating: "m", count: 257), cameraModel: "C", lens: .noLensData) }
        #expect(throws: PhotoError.self) { try LensRuleAssignment(profileKey: "", profileSource: .lensfun, profileVersion: "v", focalMM: 50, defaultFNumber: nil) }
        #expect(throws: PhotoError.self) { try LensRuleAssignment(profileKey: "k", profileSource: .lensfun, profileVersion: "", focalMM: 50, defaultFNumber: nil) }
        for focal in [0, 0.05, 5000.5, .nan, .infinity] {
            #expect(throws: PhotoError.self, "\(focal)") {
                try LensRuleAssignment(profileKey: "k", profileSource: .lensfun, profileVersion: "v", focalMM: focal, defaultFNumber: nil)
            }
        }
        for number in [0.4, 129, .nan] {
            #expect(throws: PhotoError.self) { try LensRuleAssignment(profileKey: "k", profileSource: .lensfun, profileVersion: "v", focalMM: 50, defaultFNumber: number) }
        }
        #expect(throws: PhotoError.self) {
            try LensRuleAssignment(profileKey: "k", profileSource: .lensfun, profileVersion: "v", focalMM: 50, defaultFNumber: nil, defaultDistanceM: 0)
        }
        #expect(throws: PhotoError.self) { try LensComponentScales(distortion: 201) }
        #expect(throws: PhotoError.self) { try LensComponentScales(vignetting: -1) }
        let rule = try LensRule(id: "rule-a", name: "N", match: match, assignment: assignment)
        #expect(throws: PhotoError.self) { try LensRules(rules: [rule, rule]) }
        let many = try (0...200).map { index in try LensRule(id: "rule-\(index)", name: "N", match: match, assignment: assignment) }
        #expect(throws: PhotoError.self) { try LensRules(rules: many) }
        #expect(try LensRules(rules: Array(many.prefix(200))).rules.count == 200)
    }

    @Test("Editing a rule increases its version and keeps its ID and match")
    func edited() throws {
        let rule = try Self.viltrox()
        let next = try rule.edited(name: "Viltrox", enable: false, scales: try LensComponentScales(vignetting: 80))
        #expect(next.id == rule.id && next.match == rule.match && next.assignment == rule.assignment)
        #expect(next.version == 2 && next.name == "Viltrox" && !next.enable && next.scales.vignetting == 80 && next.scales.distortion == 100)
    }

    @Test("Golden bytes: the Viltrox rule encodes to sorted-key canonical JSON with null for the missing distance (the committed seed)")
    func goldenRules() throws {
        let data = try LensRules(rules: [try Self.viltrox()]).encoded()
        let expected = #"{"formatVersion":1,"rules":[{"assignment":{"defaultDistanceM":null,"defaultFNumber":1.2,"focalMM":75,"profileKey":"userLCP|"#
            + Self.hashA + #"","profileSource":"userLCP","profileVersion":""# + Self.hashA
            + #""},"enable":true,"id":"rule-viltrox-75","match":{"cameraMake":"Canon","cameraModel":"Canon EOS R7","lens":{"kind":"noLensData"}},"#
            + #""name":"Viltrox 75mm F1.2 on R7","scales":{"distortion":100,"tca":100,"vignetting":100},"version":1}]}"#
        #expect(String(decoding: data, as: UTF8.self) == expected)
        #expect(data == (try Self.seed("lens-rules", "02-viltrox-no-lens-data.json")), "the committed seed is the encoder's output")
        #expect(String(decoding: try LensRules.empty.encoded(), as: UTF8.self) == #"{"formatVersion":1,"rules":[]}"#)
        let exact = String(decoding: try LensRules(rules: [try Self.exact()]).encoded(), as: UTF8.self)
        #expect(exact.contains(#""lens":{"kind":"exactModel","model":"RF50mm F1.8 STM"}"#) && exact.contains(#""defaultFNumber":null"#))
    }

    @Test("Golden bytes: the imported-profile index encodes to the committed seed (sorted keys, null camera model, no path)")
    func goldenIndex() throws {
        let first = try ImportedLensProfileEntry(
            sha256: Self.hashA, lensName: "Viltrox 75mm F1.2 XF", displayName: "Viltrox 75mm F1.2 XF (synthetic)", cameraMake: "Fujifilm",
            cameraModel: "X-T3", subProfileCount: 14, importedAt: 1_790_000_000, sourceFileName: "synthetic-other-mount-75mm.lcp"
        )
        let second = try ImportedLensProfileEntry(
            sha256: String(repeating: "ab", count: 32), lensName: "Testlens 24-70mm", displayName: "Testlens 24-70mm", cameraMake: "Canon",
            cameraModel: nil, subProfileCount: 24, importedAt: 1_790_000_100, sourceFileName: "native zoom.LCP"
        )
        let index = try ImportedLensProfileIndex(entries: [first, second])
        #expect(try index.encoded() == (try Self.seed("lens-index", "02-two-profiles.json")))
        #expect(String(decoding: try ImportedLensProfileIndex.empty.encoded(), as: UTF8.self) == #"{"formatVersion":1,"profiles":[]}"#)
        #expect(index.entry(sha256: Self.hashA) == first)
        #expect(throws: PhotoError.self) { try ImportedLensProfileIndex(entries: [first, first]) }
        #expect(throws: PhotoError.self) {
            try ImportedLensProfileEntry(
                sha256: Self.hashA, lensName: "L", displayName: "L", cameraMake: "M", cameraModel: nil, subProfileCount: 1, importedAt: 0,
                sourceFileName: "Profiles/x.lcp"
            )
        }
        #expect(throws: PhotoError.self) {
            try ImportedLensProfileEntry(
                sha256: Self.hashA.uppercased(), lensName: "L", displayName: "L", cameraMake: "M", cameraModel: nil, subProfileCount: 1, importedAt: 0,
                sourceFileName: "x.lcp"
            )
        }
    }
}
