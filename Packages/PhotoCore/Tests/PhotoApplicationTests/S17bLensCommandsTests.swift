import Foundation
import PhotoContracts
@testable import PhotoApplication
import PhotoDomain
import Testing

/// S17b: the application side of Lens Corrections — the rows' patches and values, the per-photo
/// commands, the rows' own availability and the panel's words.
@Suite("S17b lens commands, rows and texts")
struct S17bLensCommandsTests {
    static func reference(source: LensProfileSourceID = .lensfun, relation: LensMountRelation = .native) throws -> LensProfileReference {
        try LensProfileReference(
            calibAspect: 1.5, calibCrop: 1.5, key: source == .userLCP ? "userLCP|\(String(repeating: "a", count: 64))" : "Viltrox|75mm",
            mountRelation: relation, name: "Viltrox 75mm F1.2", source: source, sourceVersion: String(repeating: "a", count: 64)
        )
    }

    static func resolution(fNumber: Double = 1.2) throws -> LensProfileResolution {
        try LensProfileResolution(distortion: .poly3(k1: 0.01), tca: nil, vignetting: .pa(k1: -0.4 * 1.2 / fNumber, k2: 0, k3: 0), flags: [],
                                  imageCrop: 1.613, orientation: .up, realFocal: 75)
    }

    static func assignment(fNumber: Double = 1.2, source: LensProfileSourceID = .userLCP) throws -> LensAssignment {
        LensAssignment(
            profile: try reference(source: source, relation: .otherMount), resolved: try resolution(fNumber: fNumber),
            selection: try LensSelection(mode: .rule, ruleID: "rule-viltrox"),
            shot: try LensShotParameters(focalMM: 75, focalSource: .rule, fNumber: fNumber, apertureSource: .rule)
        )
    }

    @Test("The lens rows: control IDs, values in a recipe, clamped patches that carry the source size")
    func rows() throws {
        #expect(DevelopControl.lensProfileRows.map(\.controlID) == ["lens.distortionScale", "lens.vignettingScale"])
        #expect(DevelopControl.lensManualRows.map(\.controlID) == ["lens.manualDistortion", "lens.manualVignetting", "lens.manualMidpoint"])
        let source = GeometrySourceSize(width: 6960, height: 4640)
        #expect(DevelopControl.lensScale(.distortion).patch(250, source: source) == .lens(.setScale(.distortion, 200, source: source)))
        #expect(DevelopControl.lensManual(.vignettingMidpoint).patch(-3, source: nil) == .lens(.setManual(.vignettingMidpoint, 0, source: nil)))
        #expect(DevelopControl.lensScale(.vignetting).label == "Vignetting Amount" && DevelopControl.lensManual(.distortion).label == "Manual Distortion")
        #expect(!DevelopControl.lensScale(.distortion).isProviderStage, "route B: a gain on the materialized surface, no re-decode")
        #expect(DevelopControl.lensScale(.distortion).clippingDiagnostic == nil && !DevelopControl.lensManual(.distortion).hasDiagnostic)
        var values = DevelopValues()
        values = DevelopControl.lensManual(.vignettingAmount).setting(40, in: values)
        #expect(values.lensManual.vignettingAmount == 40 && DevelopControl.lensManual(.vignettingAmount).value(in: values) == 40)
        #expect(DevelopControl.lensScale(.distortion).value(in: values) == 100, "the default amount")
    }

    @Test("A row that would do nothing says why (no control that looks working and does nothing)")
    func inactiveRows() throws {
        let values = DevelopValues()
        #expect(DevelopControl.lensScale(.distortion).effectInactiveReason(in: values)?.contains("No lens profile") == true)
        let assigned = LensProfileValues.identity.with(try Self.assignment(), enable: true)
        #expect(DevelopControl.lensScale(.distortion).effectInactiveReason(in: DevelopValues(lensProfile: assigned)) == nil)
        #expect(DevelopControl.lensScale(.distortion).effectInactiveReason(in: DevelopValues(lensProfile: assigned.with(enabled: false)))?
            .contains("Enable Profile Corrections") == true)
        #expect(DevelopControl.lensManual(.vignettingMidpoint).effectInactiveReason(in: values) == LensControls.midpointInactiveReason)
        #expect(DevelopControl.lensManual(.vignettingMidpoint).effectInactiveReason(in: DevelopValues(lensManual: try LensManualValues(vignettingAmount: 5))) == nil)
    }

    @Test("Commands: an assignment result becomes one edit.lens patch; nothing assigned makes none; typed apertures are parsed strictly")
    func commands() throws {
        let assignment = try Self.assignment()
        let source = GeometrySourceSize(width: 6960, height: 4640)
        let patch = try #require(LensCommands.patch(for: .assigned(assignment, step: .rule), source: source))
        #expect(patch.commandKind == EditCommandKind.lens && patch.historyLabel == "Lens Rule")
        #expect(LensCommands.patch(for: .notAssigned(.noProfile), source: source) == nil)
        #expect(LensCommands.patch(for: .unavailable(PhotoError(.integrityFailure, safeDiagnostic: "x")), source: nil) == nil)
        #expect(LensCommands.setEnabled(false, source: nil).historyLabel == "Disable Profile Corrections")
        #expect(LensCommands.fNumber(from: "1.2") == 1.2 && LensCommands.fNumber(from: "f/4") == 4 && LensCommands.fNumber(from: " F2.8 ") == 2.8)
        #expect(LensCommands.fNumber(from: "") == nil && LensCommands.fNumber(from: "f/0.1") == nil && LensCommands.fNumber(from: "abc") == nil)
        // The per-photo aperture changes the vignetting terms only (V-4 at the value level).
        let base = LensProfileValues.identity.with(assignment, enable: true)
        let f4 = base.with(try Self.assignment(fNumber: 4), enable: nil)
        #expect(f4.resolved?.distortion == base.resolved?.distortion && f4.resolved?.vignetting != base.resolved?.vignetting)
        #expect(f4.scales == base.scales && f4.enabled)
    }

    @Test("Panel words: assignment labels, the aperture line, the coverage part and the defaults note")
    func texts() throws {
        let values = LensProfileValues.identity.with(try Self.assignment(), enable: true)
        #expect(LensStatusText.assignmentLabels(values) == "Viltrox 75mm F1.2 · user-assigned · other mount · imported LCP · unqualified")
        #expect(LensStatusText.apertureLine(values.shot) == "Aperture f/1.2 (from the rule)")
        let entered = try LensShotParameters(focalMM: 75, focalSource: .manual, fNumber: 4, apertureSource: .manual)
        #expect(LensStatusText.apertureLine(entered) == "Aperture f/4 (entered)" && LensStatusText.apertureLine(.none) == "Aperture: none")
        #expect(LensStatusText.assignedProfileLine(values)?.hasPrefix("Viltrox 75mm F1.2 · Adobe (imported by you) · aaaaaaaa · used on this Mac only") == true)
        #expect(LensStatusText.assignedProfileLine(.identity) == nil)
        let shot = LensShotIdentity(cameraMake: "Canon", cameraModel: "Canon EOS R7", lensModel: nil, focalLength: nil, fNumber: nil, imageWidth: 6960,
                                    imageHeight: 4640)
        let report = LensCorrectionReport(
            shot: shot, database: .loading, cameraMount: nil, cameraCrop: nil, outcome: .unidentified(.noLensModel),
            components: [
                LensComponentStatus(component: .distortion, state: .appliedByTruongRoom, profileAvailable: true, labels: [.unqualified]),
                LensComponentStatus(component: .vignetting, state: .appliedByTruongRoom, profileAvailable: true, labels: [.unqualified]),
                LensComponentStatus(component: .chromaticAberration, state: .notApplied(.componentNotInProfile), profileAvailable: false, labels: []),
            ],
            resolved: nil, hasQualificationEvidence: false
        )
        #expect(LensStatusText.coverageText(report, profile: values) == "Lens: distortion+vignetting TruongRoom (imported LCP, unqualified)")
        #expect(LensStatusText.lensLine(LensCorrectionReport(
            shot: shot, database: .available(sourceID: "s", version: "v", license: "l", fileCount: 1, lensCount: 1, cameraCount: 1),
            cameraMount: nil, cameraCrop: nil, outcome: .unidentified(.noLensModel), components: [], resolved: nil, hasQualificationEvidence: false
        )) == "None in the file (manual lens?)")
    }

    @Test("Provider kind replaces sourceIsRaw: a rendered recipe or inspection is `rendered`")
    func providerKind() throws {
        // Batch B1-H: nothing recorded is "unknown" (batch B1-C's rule: never assumed to be a RAW), not `.raw`.
        #expect(LensSourceProviderKind.of(recipe: nil, inspection: nil) == .unknown)
        #expect(!LensStatusRequest(shot: LensShotIdentity(cameraMake: nil, cameraModel: nil, lensModel: nil, focalLength: nil, fNumber: nil,
                                                           imageWidth: 1, imageHeight: 1), decoder: nil).sourceIsRaw)
        let rendered = RawInspection(
            providerID: RenderedProviderIdentity.providerID, supportedDecoderVersions: [], defaultDecoderVersion: "1", nativeWidth: 10, nativeHeight: 10,
            providerOrientation: 1, cameraModelListed: nil, controls: [], lensCorrection: LensCorrectionState(supported: false, enabled: false),
            decodability: .decodable
        )
        #expect(LensSourceProviderKind.of(recipe: nil, inspection: rendered) == .rendered)
        let request = LensStatusRequest(shot: LensShotIdentity(cameraMake: nil, cameraModel: nil, lensModel: nil, focalLength: nil, fNumber: nil,
                                                               imageWidth: 1, imageHeight: 1), decoder: nil, providerKind: .rendered)
        #expect(!request.sourceIsRaw && request.appliedByGraph.isEmpty)
    }

    /// Batch B2-A lease 9: the coverage line said "Lens corrections: none applied (unknown)" while the
    /// photo's edit applied the RF 100-400 profile. The line now names what the edit applies; a photo
    /// whose edit applies nothing keeps the decoder's statement (S17a RU-1 reads it).
    @Test("Coverage line: the lens part names what the photo's edit applies; nothing applied keeps the decoder's words")
    func coverageLineLensPart() throws {
        let shot = LensShotIdentity(cameraMake: "Canon", cameraModel: "Canon EOS R7", lensModel: "RF100-400mm F5.6-8 IS USM", focalLength: 100,
                                    fNumber: 5.6, imageWidth: 6960, imageHeight: 4640)
        func report(_ states: [LensComponentState]) -> LensCorrectionReport {
            LensCorrectionReport(
                shot: shot, database: .loading, cameraMount: nil, cameraCrop: nil, outcome: .noEntry,
                components: zip([LensComponent.distortion, .vignetting, .chromaticAberration], states).map {
                    LensComponentStatus(component: $0.0, state: $0.1, profileAvailable: true, labels: [.unqualified])
                },
                resolved: nil, hasQualificationEvidence: false
            )
        }
        let lensfun = LensProfileValues.identity.with(try Self.assignment(source: .lensfun), enable: true)
        let applied = report([.appliedByTruongRoom, .appliedByTruongRoom, .appliedByTruongRoom])
        let part = try #require(LensStatusText.coverageLinePart(applied, profile: lensfun))
        #expect(part == "Lens: distortion+vignetting+CA TruongRoom (Lensfun, unqualified)")
        let off = report([.notApplied(.disabledInRecipe), .notApplied(.disabledInRecipe), .notApplied(.disabledInRecipe)])
        #expect(LensStatusText.coverageLinePart(off, profile: lensfun.with(enabled: false)) == nil, "nothing applied: no lens part")

        let inspection = S04DevelopTests.inspection()
        let record = S04DevelopTests.record(model: "Canon EOS R7")
        let line = DevelopStatusText.coverage(state: .decodable, inspection: inspection, record: record, lens: part)
        #expect(line.contains("Lens: distortion+vignetting+CA TruongRoom (Lensfun, unqualified)"), "\(line)")
        #expect(!line.contains("Lens corrections: none applied"), "never 'none applied' beside an applied profile: \(line)")
        #expect(line.contains("Tier A camera — qualification incomplete") && line.hasSuffix(DevelopStatusText.coverageCaveat))
        let plain = DevelopStatusText.coverage(state: .decodable, inspection: inspection, record: record, lens: nil)
        #expect(plain.contains("Lens corrections: none applied (unknown)"), "no lens part: the decoder's statement stays: \(plain)")
        // A state that renders nothing says so whatever the edit holds.
        #expect(!DevelopStatusText.coverage(state: .offline, inspection: inspection, record: record, lens: part).contains("TruongRoom"))
    }
}
