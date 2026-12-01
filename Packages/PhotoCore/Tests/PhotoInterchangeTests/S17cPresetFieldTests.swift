import Foundation
import PhotoContracts
import PhotoDomain
@testable import PhotoInterchange
import PhotoParsers
import Testing

/// S17b and S17c preset fields in INT-3's pattern (batch B1-H; ADR-071: every operator in presets;
/// ADR-031 item 5: no Adobe profile is ever named or carried). Enable Profile Corrections
/// (FT-165), the three profile amounts (FT-171…173), the Manual tab (FT-174…176) and Remove
/// Chromatic Aberration (FT-177 `crs:AutoLateralCA`) are fields of ``PresetFieldTable`` with an
/// import converter and an export encoder each; `crs:LensProfileSetup` (FT-166) is reported and
/// sets nothing; the profile name, file name, digest and "is embedded" rows (FT-167…170) are
/// metadata and never written. All structural, unverified against Lightroom.
@Suite("S17b/S17c preset fields (batch B1-H): lens corrections and AutoLateralCA")
struct S17cPresetFieldTests {
    static func field(_ name: String, _ rowID: String, _ value: CRSTypedValue?, lexical: String?, problem: CRSFieldProblem? = nil) -> CRSField {
        CRSField(name: name, path: name, rowID: rowID, lexical: lexical, value: value, problem: problem)
    }

    static func ca(_ value: CRSTypedValue?, lexical: String?, problem: CRSFieldProblem? = nil) -> CRSField {
        field("AutoLateralCA", "FT-177", value, lexical: lexical, problem: problem)
    }

    static let rows: [(rowID: String, name: String, path: String, low: Int, high: Int)] = [
        ("FT-165", "LensProfileEnable", PresetFieldTable.lensEnablePath, 0, 1),
        ("FT-171", "LensProfileDistortionScale", PresetFieldTable.lensScalePath(.distortion), 0, 200),
        ("FT-172", "LensProfileVignettingScale", PresetFieldTable.lensScalePath(.vignetting), 0, 200),
        ("FT-173", "LensProfileChromaticAberrationScale", PresetFieldTable.lensScalePath(.tca), 0, 200),
        ("FT-174", "LensManualDistortionAmount", PresetFieldTable.lensManualPath(.distortion), -100, 100),
        ("FT-175", "VignetteAmount", PresetFieldTable.lensManualPath(.vignettingAmount), -100, 100),
        ("FT-176", "VignetteMidpoint", PresetFieldTable.lensManualPath(.vignettingMidpoint), 0, 100),
        ("FT-177", "AutoLateralCA", PresetFieldTable.caAutoEnabledPath, 0, 1),
    ]

    @Test("Import: 1 and 0 switch Remove Chromatic Aberration; another number or a typed problem converts nothing")
    func importConverter() {
        #expect(PresetApplyPlan.hasConverter(rowID: "FT-177"))
        #expect(PresetApplyPlan.convert(Self.ca(.integer(1), lexical: "1"))?.delta.settings == [PresetFieldTable.caAutoEnabledPath: .integer(1)])
        #expect(PresetApplyPlan.convert(Self.ca(.integer(0), lexical: "0"))?.delta.settings == [PresetFieldTable.caAutoEnabledPath: .integer(0)])
        #expect(PresetApplyPlan.convert(Self.ca(.integer(2), lexical: "2")) == nil)
        #expect(PresetApplyPlan.convert(Self.ca(.decimal(0.5), lexical: "0.5")) == nil)
        #expect(PresetApplyPlan.convert(Self.ca(.integer(1), lexical: "1", problem: .notAFlag)) == nil)
    }

    @Test("Every lens row has a converter to its table field, its range enforced; the field map names the operation, parameter and version")
    func lensRows() throws {
        for row in Self.rows {
            #expect(PresetApplyPlan.hasConverter(rowID: row.rowID), "\(row.rowID)")
            let field = try #require(PresetFieldTable.field(row.path), "\(row.path)")
            #expect(field.storable && field.exportable, "\(row.path)")
            for value in [row.low, row.high] {
                let converted = PresetApplyPlan.convert(Self.field(row.name, row.rowID, .integer(value), lexical: String(value)))
                #expect(converted?.delta.settings == [row.path: .integer(value)], "\(row.rowID) \(value)")
            }
            #expect(PresetApplyPlan.convert(Self.field(row.name, row.rowID, .integer(row.high + 1), lexical: String(row.high + 1))) == nil, "\(row.rowID) above its range")
            #expect(PresetApplyPlan.convert(Self.field(row.name, row.rowID, .integer(row.low - 1), lexical: String(row.low - 1))) == nil, "\(row.rowID) below its range")
            let entry = try #require(XMPFieldMap.entry(rowID: row.rowID))
            // ADR-131: FT-177 maps to caAuto version 2; the lens rows stay version 1.
            #expect("\(entry.operation).\(entry.parameter)" == row.path && entry.version == (row.rowID == "FT-177" ? 2 : 1) && entry.unverifiedMapping,
                    "\(row.rowID)")
            #expect(entry.operation == field.operation && entry.version == field.version)
            // Export: the one row, the same integer, through the row's own encoder.
            #expect(PresetApplyPlan.exportRows(for: row.path) == [row.rowID])
            let exported = try #require(PresetApplyPlan.exportValues(path: row.path, value: .integer(row.high)))
            #expect(exported.count == 1 && exported[0].rowID == row.rowID && exported[0].value == .integer(row.high))
            #expect(CRSFieldTable.exportEncoders[row.rowID] != nil, "\(row.rowID) has an export encoder")
        }
        #expect(CRSFieldTable.encode(.integer(1), rowID: "FT-177") == CRSFieldTable.encode(.integer(1), rowID: "FT-165"))
    }

    @Test("LensProfileSetup is reported and sets nothing; an unknown setup is unsupported; no profile name, file, digest or setup is ever exported")
    func setupAndProfileIdentityAreNeverSettings() throws {
        let setup = { (text: String) in Self.field("LensProfileSetup", "FT-166", .text(text), lexical: text) }
        for known in ["LensDefaults", "Auto", "Custom"] {
            let converted = try #require(PresetApplyPlan.convert(setup(known)), "\(known)")
            #expect(converted.delta.isEmpty && converted.note == "the lens setup is reported; each photo keeps its own profile")
        }
        #expect(PresetApplyPlan.convert(setup("SomethingElse")) == nil)
        // ADR-031 item 5: the rows that would name an Adobe profile have no converter and no encoder,
        // and no native preset field maps to them or to the setup row.
        for rowID in ["FT-166", "FT-167", "FT-168", "FT-169", "FT-170"] {
            #expect(CRSFieldTable.exportEncoders[rowID] == nil, "\(rowID) is never written")
            #expect(!PresetFieldTable.all.contains { PresetApplyPlan.exportRows(for: $0.path).contains(rowID) }, "\(rowID)")
        }
        for rowID in ["FT-167", "FT-168", "FT-169", "FT-170"] {
            #expect(!PresetApplyPlan.hasConverter(rowID: rowID), "\(rowID) is report-only metadata")
        }
        // A preset setting is a plain number: no field of the lens operations holds a profile, its
        // resolved terms, its selection or the shot values.
        let lensPaths = PresetFieldTable.all.filter { [LensProfileValues.operationID, LensManualValues.operationID, CAAutoValues.operationID].contains($0.operation) }
            .map(\.path).sorted()
        #expect(lensPaths == Self.rows.map(\.path).sorted())
    }

    @Test("A preset file with every lens field: all supported with the unverified label, applied as the same numbers; our export reads back as itself")
    func presetFileAndRoundTrip() throws {
        let settings: [(String, String)] = [
            ("LensProfileEnable", "1"), ("LensProfileSetup", "LensDefaults"), ("LensProfileName", "Adobe (Some Lens)"),
            ("LensProfileDistortionScale", "120"), ("LensProfileVignettingScale", "80"), ("LensProfileChromaticAberrationScale", "100"),
            ("LensManualDistortionAmount", "-12"), ("VignetteAmount", "+25"), ("VignetteMidpoint", "40"), ("AutoLateralCA", "1"),
        ]
        let report = try Vectors.report(Vectors.preset(settings))
        let byName = Dictionary(uniqueKeysWithValues: report.fields.map { ($0.name, $0) })
        for name in settings.map(\.0) where name != "LensProfileName" {
            #expect(byName[name]?.outcome == .supported, "\(name): \(byName[name]?.reason ?? "missing")")
        }
        #expect(byName["LensProfileName"]?.outcome == .metadata, "the profile's name is reported, never a setting")
        #expect(report.fields.allSatisfy { !$0.reason.contains("arrives with S17") }, "no lens row is deferred to a slice that is in this build")
        let expected: [String: PresetSettingValue] = [
            PresetFieldTable.lensEnablePath: .integer(1), PresetFieldTable.lensScalePath(.distortion): .integer(120),
            PresetFieldTable.lensScalePath(.vignetting): .integer(80), PresetFieldTable.lensScalePath(.tca): .integer(100),
            PresetFieldTable.lensManualPath(.distortion): .integer(-12), PresetFieldTable.lensManualPath(.vignettingAmount): .integer(25),
            PresetFieldTable.lensManualPath(.vignettingMidpoint): .integer(40), PresetFieldTable.caAutoEnabledPath: .integer(1),
        ]
        #expect(report.delta.settings == expected)
        // Native document → Lightroom-format bytes → strict import: the same settings; the bytes
        // name no profile and no setup.
        let delta = PresetRecipeDelta(settings: expected)
        let trip = try INT3PresetFieldTests.roundTrip(delta)
        #expect(trip.plan.omitted.isEmpty && trip.plan.written.count == expected.count)
        #expect(trip.report?.delta.settings == expected)
        let text = String(decoding: try #require(trip.bytes), as: UTF8.self)
        for never in ["LensProfileName", "LensProfileFilename", "LensProfileDigest", "LensProfileSetup", "LensProfileIsEmbedded"] {
            #expect(!text.contains(never), "\(never) is never written")
        }
    }

    @Test("Rendered-file white balance (IncrementalTemperature/Tint): deferred with the truthful reason, naming no slice")
    func renderedWhiteBalanceReason() throws {
        let report = try Vectors.report(Vectors.preset([("IncrementalTemperature", "+10"), ("IncrementalTint", "-5")]))
        for name in ["IncrementalTemperature", "IncrementalTint"] {
            let line = try #require(report.fields.first { $0.name == name })
            #expect(line.outcome == .deferred && line.slice == nil, "\(name): \(line.outcome)")
            #expect(line.reason.hasSuffix("not available for this file type in this build") && !line.reason.contains("arrives with"), "\(line.reason)")
        }
        #expect(report.delta.isEmpty)
    }
}
