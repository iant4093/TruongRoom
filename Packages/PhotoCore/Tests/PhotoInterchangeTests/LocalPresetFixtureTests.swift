import Foundation
import PhotoContracts
import PhotoDomain
@testable import PhotoInterchange
import PhotoParsers
import Testing

/// The private preset fixtures (document 36: P001–P006), given explicitly as
/// `TR_LOCAL_PRESET_FIXTURES` (`Scripts/test-unit.sh --local-preset-fixtures <folder>`). The
/// folder is private and read-only: its files are hashed before and after, read, and copied
/// into a scratch folder for the registry test; nothing in it is changed, and nothing derived
/// from it is committed. Without the variable every test here is skipped and must be reported
/// **NOT RUN** (never a pass).
///
/// No expected number from the private files is stated in this source. The expectations are
/// recomputed from this build's capability set and the public field table:
/// every field of a fixture appears in its report; a field is supported only when its operation
/// is in the capability set and has a converter (INT-3: a value rule may still make it inert or
/// unsupported, with its reason), and a mapped field of an operation not in the set is deferred
/// with its slice named; nothing is dropped; the outcome follows from the counts. A reviewer compares
/// the written summary (`TR_S22_LOCAL_EVIDENCE`, a Git-ignored folder) with the lab's fixture
/// outcomes by hand, or passes them as `TR_LOCAL_PRESET_EXPECTATIONS` (a private JSON file:
/// `{"<file name>": {"outcome": "...", "applicable": n, "corrections": n}}`).
let localPresetFolder: URL? = ProcessInfo.processInfo.environment["TR_LOCAL_PRESET_FIXTURES"]
    .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }

let localPresetSkipNote: Comment = "set TR_LOCAL_PRESET_FIXTURES (Scripts/test-unit.sh --local-preset-fixtures) — NOT RUN otherwise"

@Suite("S22a private preset fixtures (local only)", .serialized)
struct LocalPresetFixtureTests {

    struct Fixture {
        let name: String
        let url: URL
        let bytes: [UInt8]
        var hash: String { Vectors.sha256(bytes).hex }
    }

    static func fixtures() throws -> [Fixture] {
        let folder = try #require(localPresetFolder)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
            .filter { $0.lowercased().hasSuffix(".xmp") }.sorted()
        return try names.map { name in
            let url = folder.appending(path: name, directoryHint: .notDirectory)
            return Fixture(name: name, url: url, bytes: [UInt8](try Data(contentsOf: url)))
        }
    }

    /// Whether this build may support a field, recomputed from the public table, the field map and
    /// the capability set (not from the evaluator under test). A value rule (a vignette style,
    /// splits given alone, …) can still make such a field inert or unsupported, never supported
    /// otherwise.
    static func expectedSupported(_ field: CRSField, capabilities: DevelopCapabilitySet) -> Bool {
        guard field.problem == nil, !field.isInertValue, let row = field.row, let entry = XMPFieldMap.entry(rowID: row.rowID),
              row.support == .beta1Supported || row.support == .beta1Substituted, !field.isUnrecognizedValue
        else { return false }
        return capabilities.renders(entry.operation, version: entry.version) && PresetApplyPlan.hasConverter(rowID: row.rowID)
    }

    @Test("Private fixtures: every file parses inside the bounds, is a valid develop preset, and no field is dropped from its report",
          .enabled(if: localPresetFolder != nil, localPresetSkipNote))
    func classification() throws {
        let fixtures = try Self.fixtures()
        #expect(fixtures.count >= 6, "the six private fixtures of document 36")
        var summary: [[String: Any]] = []
        for fixture in fixtures {
            let document = try CRSClassifierCore.classify(bytes: fixture.bytes, context: .presetFile)
            #expect(document.documentClass == .developPreset, "\(fixture.name)")
            #expect(document.isValid, "\(fixture.name): \(document.invalidFields.map(\.name))")
            let report = PresetCompatibility.evaluate(document, capabilities: .current, destination: nil)
            #expect(report.outcome != .unsupported, "\(fixture.name): \(report.reasons)")

            // Nothing is dropped: one report line per field (the corrections root is reported as corrections).
            let global = document.fields.filter { $0.name != PresetCompatibility.correctionRoot }
            #expect(report.fields.map(\.name) == global.map(\.name), "\(fixture.name)")
            #expect(report.corrections.count == document.corrections.count, "\(fixture.name)")
            #expect(report.counts.invalid == 0 && report.counts.settings + report.counts.metadata + report.counts.inert == global.count, "\(fixture.name)")

            // Supported only where the capability set and a converter allow it; a field they allow that is not
            // supported is inert or unsupported with its reason (a value rule); every mapped field of an
            // operation outside the set is deferred with its slice.
            let possible = Set(global.filter { Self.expectedSupported($0, capabilities: .current) }.map(\.name))
            let supported = report.fields.filter { $0.outcome == .supported }
            #expect(Set(supported.map(\.name)).isSubset(of: possible), "\(fixture.name)")
            for line in report.fields where possible.contains(line.name) && line.outcome != .supported {
                #expect([.inert, .unsupported, .deferred].contains(line.outcome) && !line.reason.isEmpty, "\(fixture.name) \(line.name)")
            }
            #expect(report.appliedRowIDs.count == report.applicableCount, "\(fixture.name)")
            for line in report.fields where line.outcome == .deferred && line.slice != nil {
                let stated = line.reason.contains(PresetCompatibility.Phrase.notInBuild) || line.reason == PresetCompatibility.Phrase.noConverter
                #expect(stated, "\(fixture.name) \(line.name): \(line.reason)")
            }
            for (line, field) in zip(report.fields, global) where line.outcome == .deferred || line.outcome == .unsupported || line.outcome == .unknown {
                #expect(!line.reason.isEmpty, "\(fixture.name) \(field.name): an omitted field states its reason")
            }
            // The delta holds only valid settings of rendered operations; Exposure to 0.01 EV.
            #expect(report.delta.isValid, "\(fixture.name)")
            #expect(report.delta.operations.allSatisfy { DevelopCapabilitySet.current.renders($0) }, "\(fixture.name)")
            let exposureApplied = report.fields.contains { $0.name == "Exposure2012" && $0.outcome == .supported }
            if exposureApplied, let number = document.field("Exposure2012")?.value?.number {
                #expect(report.delta.exposure?.hundredths == Int((number * 100).rounded()), "\(fixture.name)")
            }
            let lensNames: Set<String> = [
                "LensProfileEnable", "LensProfileSetup", "LensProfileDistortionScale", "LensProfileVignettingScale",
                "LensProfileChromaticAberrationScale", "LensManualDistortionAmount", "VignetteAmount", "VignetteMidpoint",
            ]
            // Batch B1-H: the lens settings are fields of the preset table. A supported LensProfileSetup alone sets
            // nothing (it is reported; each photo keeps its own profile).
            let lensApplied = report.fields.contains { lensNames.contains($0.name) && $0.name != "LensProfileSetup" && $0.outcome == .supported }
            let lensOperations: Set<String> = [LensProfileValues.operationID, LensManualValues.operationID]
            #expect(!report.delta.operations.isDisjoint(with: lensOperations) == lensApplied, "\(fixture.name)")
            // The outcome follows from the counts.
            let adaptive = report.corrections.contains(where: \.adaptive)
            let blocking = report.counts.deferred + report.counts.unsupported + report.counts.unknown > 0 || !report.corrections.isEmpty
            let outcome: PresetOutcome = adaptive ? .needsAdaptive : (blocking ? .partial : (report.counts.substituted > 0 ? .fullyWithSubstitutions : .fully))
            #expect(report.outcome == outcome, "\(fixture.name)")
            #expect(report.canApplyFully == (outcome.allowsFullApply && !report.delta.isEmpty), "\(fixture.name)")

            // With no operator at all, nothing is applicable and the same fields are deferred instead.
            let none = PresetCompatibility.evaluate(document, capabilities: DevelopCapabilitySet(operations: []), destination: nil)
            #expect(none.applicableCount == 0 && none.delta.isEmpty && none.counts.supported == 0, "\(fixture.name)")
            #expect(none.counts.deferred >= report.counts.deferred + report.counts.supported, "\(fixture.name)")

            summary.append([
                "file": fixture.name, "sha256": fixture.hash, "outcome": report.outcome.rawValue, "applicable": report.applicableCount,
                "corrections": report.corrections.count, "adaptiveCorrections": report.corrections.filter(\.adaptive).count,
                "supported": report.counts.supported, "substituted": report.counts.substituted, "deferred": report.counts.deferred,
                "unsupported": report.counts.unsupported, "unknown": report.counts.unknown, "inert": report.counts.inert,
                "metadata": report.counts.metadata, "unverifiedMapping": report.unverifiedMappingCount,
                "defaultAssumed": report.defaultAssumedCount, "warnings": report.warnings.map(\.rawValue),
                "deferredBySlice": Dictionary(grouping: report.fields.filter { $0.outcome == .deferred }, by: { $0.slice ?? "-" }).mapValues(\.count),
            ])
        }
        try Self.compareWithLocalExpectations(summary)
        try Self.writeEvidence(["capabilitySet": DevelopCapabilitySet.current.canonicalText, "tableVersion": CRSFieldTable.version, "fixtures": summary])
    }

    @Test("Private fixtures: copies import into a scratch library as one registration each; the originals stay byte-identical",
          .enabled(if: localPresetFolder != nil, localPresetSkipNote))
    func registry() async throws {
        let fixtures = try Self.fixtures()
        let before = fixtures.map(\.hash)
        let scratch = try Scratch("local-fixtures")
        defer { scratch.remove() }
        let copies = scratch.root.appending(path: "copies", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: copies, withIntermediateDirectories: true)
        var urls: [URL] = []
        for fixture in fixtures {
            let url = copies.appending(path: fixture.name, directoryHint: .notDirectory)
            try Data(fixture.bytes).write(to: url)
            urls.append(url)
        }
        let storage = TestPresetStorage(root: scratch.root.appending(path: "DevelopPresets", directoryHint: .isDirectory))
        let library = PresetLibrary(storage: storage)
        _ = try await library.load()
        let plan = try await library.prepareImport(of: urls)
        #expect(plan.registrableCount == fixtures.count && plan.membersNeedingChoice.isEmpty)
        let report = try await library.commitImport(plan.importID, choices: [:])
        #expect(report.count(.registered) == fixtures.count && report.rows.count == fixtures.count)
        #expect(storage.count(.replaceManifest) == 1 && storage.stagingNames().isEmpty)
        #expect(Set(storage.sourceNames()) == Set(before.map { $0 + ".xmp" }), "the stored sources are the exact bytes")
        // Each stored classification equals a fresh evaluation of the same bytes.
        for row in report.rows {
            let match = fixtures.first(where: { $0.hash == row.sourceHash?.hex })
            let fixture = try #require(match)
            let document = try CRSClassifierCore.classify(bytes: fixture.bytes, context: .presetFile)
            let fresh = PresetCompatibility.evaluate(document, capabilities: .current, destination: nil)
            #expect(row.summary == fresh.summary(classifiedSequence: 1), "\(fixture.name)")
        }
        // A second import of the same copies is idempotent.
        let again = try await library.prepareImport(of: urls)
        let repeated = try await library.commitImport(again.importID, choices: [:])
        #expect(repeated.count(.alreadyImported) == fixtures.count && repeated.changedCount == 0 && storage.count(.replaceManifest) == 1)

        let after = try Self.fixtures().map(\.hash)
        #expect(after == before, "the private fixtures are unchanged")
    }

    /// Compares with a private expectations file when one is given; otherwise nothing is asserted here.
    static func compareWithLocalExpectations(_ summary: [[String: Any]]) throws {
        guard let path = ProcessInfo.processInfo.environment["TR_LOCAL_PRESET_EXPECTATIONS"], !path.isEmpty else { return }
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path)))
        let expectations = try #require(object as? [String: [String: Any]])
        for entry in summary {
            let name = entry["file"] as? String ?? ""
            guard let expected = expectations[name] else {
                Issue.record("no local expectation for fixture \(name)")
                continue
            }
            for key in ["outcome", "applicable", "corrections", "adaptiveCorrections", "deferred", "unsupported", "unknown"] where expected[key] != nil {
                #expect("\(expected[key] ?? "")" == "\(entry[key] ?? "")", "\(name) \(key)")
            }
        }
    }

    /// Writes the per-fixture summary to the Git-ignored evidence folder named by `TR_S22_LOCAL_EVIDENCE`.
    static func writeEvidence(_ object: [String: Any]) throws {
        guard let path = ProcessInfo.processInfo.environment["TR_S22_LOCAL_EVIDENCE"], !path.isEmpty else { return }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: folder.appending(path: "local-preset-fixture-outcomes.json", directoryHint: .notDirectory), options: .atomic)
    }
}
