import Foundation
import PhotoContracts
@testable import PhotoApplication
import PhotoDomain
import Testing

/// S17c: the application side of Remove Chromatic Aberration — the command, the estimate stored by
/// a photo's next commit (S17 brief section 6: "written into caAuto.resolved at the next commit"),
/// the lens defaults rule (on for new photos; a photo's own choice kept) and the panel's words.
@Suite("S17c automatic CA: command, next-commit storage, lens defaults, texts")
struct S17cAutoCACommandsTests {
    let asset = try! AssetID(string: "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0")
    var baseline: DevelopRecipe { DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero) }
    static let pin = DecoderPin(providerID: "apple.cirawfilter", decoderVersion: "9")

    static func estimate() throws -> CAAutoResolution {
        try CAAutoResolution(status: .estimated, c1R: 0.00031, c3R: 0.00019, c1B: -0.00029, c3B: -0.00021)
    }

    @Test("The command: Remove Chromatic Aberration on carries the estimate Develop has; off never does")
    func command() throws {
        let estimate = try Self.estimate()
        #expect(LensCommands.setRemoveChromaticAberration(true, estimate: estimate) == .lens(.setCAAuto(true, estimate: estimate)))
        #expect(LensCommands.setRemoveChromaticAberration(false, estimate: estimate) == .lens(.setCAAuto(false, estimate: nil)))
        #expect(LensCommands.setRemoveChromaticAberration(true, estimate: nil).historyLabel == "Remove Chromatic Aberration")
    }

    @Test("ADR-131: the next commit stores only an estimate of the pending operation's own version; the details line shows v2's translation")
    @MainActor func nextCommitKeepsVersions() throws {
        let v2 = try CAAutoResolution(status: .estimated, c1R: 0.00031, c3R: 0.00019, txR: 0.12, tyR: -0.05, txB: -0.58, tyB: -0.33)
        let v1 = try CAAutoResolution(status: .estimated, c1R: 0.00031, c3R: 0.00019, version: 1)
        let exposure = EditPatch.setExposure(try ExposureValue(hundredths: 40))
        let pendingV1 = baseline.with(caAuto: CAAutoValues(enabled: true, version: 1))
        // A v2 estimate never fills a pending v1 operation (ADR-100.1: its render is kept); a v1 estimate does.
        #expect(DurableEditController.edited(pendingV1, patch: exposure, pin: Self.pin, autoCA: v2).caAuto == pendingV1.caAuto)
        #expect(DurableEditController.edited(pendingV1, patch: exposure, pin: Self.pin, autoCA: v1).caAuto == CAAutoValues(enabled: true, resolved: v1))
        let pendingV2 = baseline.with(caAuto: .defaultForNewPhotos)
        #expect(DurableEditController.edited(pendingV2, patch: exposure, pin: Self.pin, autoCA: v1).caAuto == .defaultForNewPhotos)
        #expect(DurableEditController.edited(pendingV2, patch: exposure, pin: Self.pin, autoCA: v2).caAuto.resolved == v2)
        // The details line: v1-like results read as before; a translation is shown in source pixels.
        #expect(!LensStatusText.autoCADetails(.resolved(v1)).contains("shift"))
        #expect(LensStatusText.autoCADetails(.resolved(v2)).hasSuffix("· shift red (+0.12, -0.05) px blue (-0.58, -0.33) px (unqualified)"))
    }

    @Test("The next commit stores the estimate of a pending caAuto; an unchanged patch writes nothing; a stored value is never replaced")
    @MainActor func nextCommitStores() throws {
        let estimate = try Self.estimate()
        let pending = baseline.with(caAuto: .defaultForNewPhotos)
        let edited = DurableEditController.edited(pending, patch: .setExposure(try ExposureValue(hundredths: 40)), pin: Self.pin, autoCA: estimate)
        #expect(edited.caAuto == CAAutoValues(enabled: true, resolved: estimate) && edited.exposure.hundredths == 40)
        #expect(edited.providerConfig.isPinned && edited.graphVersion == DevelopRecipe.currentGraphVersion)
        // A patch that changes nothing returns the base itself (its bytes and hash): nothing is stored then.
        let unchanged = DurableEditController.edited(pending, patch: .setExposure(.zero), pin: Self.pin, autoCA: estimate)
        #expect(unchanged == pending)
        // Without an estimate, the revision stays pending.
        #expect(DurableEditController.edited(pending, patch: .setExposure(try ExposureValue(hundredths: 40)), pin: Self.pin).caAuto.needsEstimate)
        // A stored estimate is kept; off stays off.
        let other = try CAAutoResolution(status: .estimated, c1R: 0.0001)
        let stored = baseline.with(caAuto: CAAutoValues(enabled: true, resolved: other))
        #expect(DurableEditController.edited(stored, patch: .setExposure(try ExposureValue(hundredths: 40)), pin: Self.pin, autoCA: estimate).caAuto.resolved == other)
        let off = baseline.with(caAuto: CAAutoValues(enabled: false, resolved: other))
        #expect(DurableEditController.edited(off, patch: .setExposure(try ExposureValue(hundredths: 40)), pin: Self.pin, autoCA: estimate).caAuto == off.caAuto)
        // The values path (Develop's transient hash) follows the same rule.
        var values = pending.values
        values.exposure = try ExposureValue(hundredths: 40)
        #expect(DurableEditController.edited(pending, values: values, pin: Self.pin, autoCA: estimate) == edited)
        // The recovered label of such a revision is the user's gesture, not "Edit".
        #expect(HistoryLabels.gestureLabel(from: pending, to: edited) == "Exposure")
    }

    @Test("Lens defaults: on (pending) for a photo without a choice; a photo's own choice is kept")
    func lensDefaults() throws {
        let fresh = baseline.upgradedToCurrentGraph()
        #expect(LensCADefaults.applied(to: fresh).caAuto == .defaultForNewPhotos)
        let off = fresh.with(caAuto: CAAutoValues(enabled: false, resolved: .notApplied(.skippedLowEdges)))
        #expect(LensCADefaults.applied(to: off) == off)
        let on = fresh.with(caAuto: CAAutoValues(enabled: true, resolved: try Self.estimate()))
        #expect(LensCADefaults.applied(to: on) == on)
    }

    @Test("The CA row's words: estimating, skipped, rejected, the profile CA not used, coverage '· CA auto', details")
    func texts() throws {
        #expect(LensStatusText.reasonText(.autoCAEstimating).contains("estimating"))
        #expect(LensStatusText.reasonText(.autoCASkipped).contains("too few strong edges"))
        #expect(LensStatusText.reasonText(.autoCARejected).contains("rejected"))
        let applied = AutoCAStatusOverlay.status(caAuto: .defaultForNewPhotos, runtimeEstimate: try Self.estimate(), profileAvailable: true)
        #expect(LensStatusText.componentLine(applied) == "applied by TruongRoom · estimated · unqualified · profile CA available, not used")
        #expect(LensStatusText.componentValue(applied) == "state=appliedByTruongRoom labels=estimated,unqualified profile=yes")
        let shot = LensShotIdentity(cameraMake: "Canon", cameraModel: "Canon EOS R7", lensModel: "RF100-400mm F5.6-8 IS USM", focalLength: 100,
                                    fNumber: 8, imageWidth: 6960, imageHeight: 4640)
        let report = LensCorrectionReport(
            shot: shot, database: .loading, cameraMount: nil, cameraCrop: nil, outcome: .noEntry,
            components: [
                LensComponentStatus(component: .distortion, state: .appliedByTruongRoom, profileAvailable: true, labels: [.unqualified]),
                LensComponentStatus(component: .vignetting, state: .appliedByTruongRoom, profileAvailable: true, labels: [.unqualified]),
                applied,
            ],
            resolved: nil, hasQualificationEvidence: false
        )
        #expect(LensStatusText.coverageText(report, profile: .identity) == "Lens: distortion+vignetting TruongRoom (Lensfun, unqualified) · CA auto")
        let caOnly = LensCorrectionReport(shot: shot, database: .loading, cameraMount: nil, cameraCrop: nil, outcome: .noEntry,
                                          components: [applied], resolved: nil, hasQualificationEvidence: false)
        #expect(LensStatusText.coverageText(caOnly, profile: .identity) == "Lens: CA auto")
        #expect(LensStatusText.autoCADetails(.estimating).contains("estimating"))
        #expect(LensStatusText.autoCADetails(.resolved(try Self.estimate())).contains("unqualified"))
        #expect(LensStatusText.autoCADetails(.resolved(.notApplied(.rejectedResidual))) == "Automatic CA: rejected: the estimate does not fit the edges")
    }
}
