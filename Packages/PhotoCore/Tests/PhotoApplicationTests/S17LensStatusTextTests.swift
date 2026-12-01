import Foundation
@testable import PhotoApplication
import PhotoDomain
import Testing

/// The words of the Lens Corrections panel (S17a brief section 7): honest about what this build
/// does (status only), about qualification ("unqualified", "disputed") and about offered profiles.
@Suite("S17a/S17b lens status text")
struct S17LensStatusTextTests {
    static let available = LensDatabaseStatus.available(
        sourceID: "lensfun-bbd4332a", version: "bbd4332a9ec566fd9aa548c9e0d8ced238c56261", license: "CC-BY-SA-3.0", fileCount: 57, lensCount: 1569,
        cameraCount: 1057
    )

    static func shot(_ lens: String?, focal: Double? = 40, aperture: Double? = 5.6) -> LensShotIdentity {
        LensShotIdentity(cameraMake: "Canon", cameraModel: "Canon EOS R7", lensModel: lens, focalLength: focal, fNumber: aperture, imageWidth: 6960, imageHeight: 4640)
    }

    static func candidate(
        _ model: String, kind: LensProfileSourceKind = .lensfunExact, relation: LensMountRelation = .native, alias: LensAliasKind? = nil,
        confirmed: Bool = false, mounts: [String] = ["Canon RF"], crop: Double = 1.6, usable: Bool = true, mismatch: String? = nil,
        evidence: String? = nil, caveats: [String] = []
    ) -> LensCandidate {
        LensCandidate(
            id: "id|\(model)", sourceKind: kind, sourceID: kind == .userLCP ? "userLCP" : "lensfun-bbd4332a",
            sourceVersion: kind == .userLCP ? String(repeating: "ab", count: 32) : "bbd4332a9ec566fd9aa548c9e0d8ced238c56261", maker: "Sigma", model: model,
            mounts: mounts, mountRelation: relation, aliasKind: alias, aliasEvidence: evidence, confirmed: confirmed, calibrationCrop: crop,
            cropUsable: usable,
            components: LensComponentAvailability(distortion: true, chromaticAberration: false, vignetting: true, focalRange: 17...40, apertureRange: 1.8...16, sampleCounts: [9, 0, 43]),
            caveats: caveats, bodyMismatch: mismatch
        )
    }

    static func report(_ outcome: LensMatchOutcome, lens: String? = "17-40mm F1.8 DC | Art 025", database: LensDatabaseStatus = available,
                       components: [LensComponentStatus]? = nil, resolved: LensResolvedTerms? = nil) -> LensCorrectionReport {
        LensCorrectionReport(
            shot: shot(lens), database: database, cameraMount: "Canon RF", cameraCrop: 1.613, outcome: outcome,
            components: components ?? LensComponent.displayOrder.map { LensComponentStatus(component: $0, state: .notApplied(.noProfile), profileAvailable: false, labels: []) },
            resolved: resolved, hasQualificationEvidence: false
        )
    }

    @Test("The lens line names the match path for every outcome and never substitutes a near name")
    func lensLine() {
        let exact = Self.candidate("Sigma 17-40mm F1.8 DC | Art 025")
        #expect(LensStatusText.lensLine(Self.report(.exact(exact))) == "Sigma 17-40mm F1.8 DC | Art 025 · exact match · Canon RF")
        let alias = Self.candidate("Sigma 56mm F1.4 DC DN | Contemporary 018", kind: .lensfunOtherMount, relation: .otherMount, alias: .otherMountSameOptics,
                                   mounts: ["Sony E", "Fujifilm X", "Leica L", "Canon EF-M", "Nikon Z"], crop: 1.534)
        #expect(LensStatusText.lensLine(Self.report(.candidatesNeedConfirmation([alias]), lens: "56mm F1.4 DC DN | Contemporary 018"))
            == "56mm F1.4 DC DN | Contemporary 018 · 1 profile needs your confirmation")
        #expect(LensStatusText.candidateLine(alias, cameraMount: "Canon RF")
            == "Sigma 56mm F1.4 DC DN | Contemporary 018 · other mount (Sony E, Fujifilm X, Leica L, Canon EF-M, Nikon Z) · same optics")
        let confirmed = Self.candidate("Sigma 56mm F1.4 DC DN | Contemporary 018", kind: .lensfunOtherMount, relation: .otherMount, alias: .otherMountUnverifiedOptics,
                                       confirmed: true, mounts: ["Sony E"])
        #expect(LensStatusText.lensLine(Self.report(.confirmed(confirmed))) == "Sigma 56mm F1.4 DC DN | Contemporary 018 · other mount (Sony E) · optics unverified · confirmed by you")
        // S17b: the missing-profile line offers the two ways out (document 33 line 98).
        #expect(LensStatusText.lensLine(Self.report(.noEntry, lens: "12mm F1.4 DC | Contemporary 025"))
            == "No profile for this lens: Import LCP… / Assign Lens…")
        #expect(LensStatusText.lensLine(Self.report(.unidentified(.noLensModel), lens: nil)) == "None in the file (manual lens?)")
        #expect(LensStatusText.lensLine(Self.report(.unidentified(.cameraNotInDatabase))).contains("camera Canon EOS R7 is not in the lens database"))
        #expect(LensStatusText.lensLine(Self.report(.ambiguous([exact, exact]))).contains("2 profiles match"))
        let uncovered = Self.candidate("X", kind: .lensfunOtherMount, relation: .otherMount, alias: .otherMountUnverifiedOptics, usable: false)
        #expect(LensStatusText.lensLine(Self.report(.candidatesNeedConfirmation([uncovered]))).contains("does not cover this sensor"))
        #expect(LensStatusText.lensLine(Self.report(.noEntry, database: .unavailable(.integrityFailure, reason: "x"))) == "Lens database unavailable: its files failed the integrity check")
        #expect(LensStatusText.lensLine(Self.report(.noEntry, database: .unavailable(.missingProfile, reason: "x"))) == "Lens database unavailable: it is not included in this build")
        #expect(LensStatusText.lensLine(Self.report(.noEntry, database: .loading)) == LensStatusText.reading)
        let adapted = Self.candidate("Y", kind: .lensfunOtherMount, relation: .adaptedViaCompat, mounts: ["Canon EF"])
        #expect(LensStatusText.relation(adapted, cameraMount: "Canon RF") == "adapted (Canon EF)")
        let lcp = Self.candidate("Z", kind: .userLCP, mismatch: "it was calibrated on another camera body")
        #expect(LensStatusText.relation(lcp, cameraMount: "Canon RF") == "imported profile, calibrated differently")
        #expect(LensStatusText.relation(Self.candidate("Z", kind: .userLCP), cameraMount: "Canon RF") == "imported profile for this camera")
    }

    @Test("Component rows: state, then labels; the machine-readable value names the same facts")
    func componentRows() {
        let ready = LensComponentStatus(component: .distortion, state: .notApplied(.applicationNotBuilt), profileAvailable: true, labels: [.unqualified, .disputed])
        #expect(LensStatusText.componentLine(ready) == "not applied: profile ready · unqualified · disputed")
        #expect(LensStatusText.componentValue(ready) == "state=notApplied:applicationNotBuilt labels=unqualified,disputed profile=yes")
        let missing = LensComponentStatus(component: .chromaticAberration, state: .notApplied(.componentNotInProfile), profileAvailable: false, labels: [])
        #expect(LensStatusText.componentLine(missing) == "not applied: no data in the profile")
        #expect(LensStatusText.componentValue(missing) == "state=notApplied:componentNotInProfile labels=none profile=no")
        #expect(LensStatusText.stateText(.appliedByDecoder) == "applied by the RAW decoder" && LensStatusText.stateText(.appliedByTruongRoom) == "applied by TruongRoom")
        #expect(LensStatusText.stateText(.unknown) == "unknown, never corrected twice")
        let labeled = LensComponentStatus(component: .vignetting, state: .appliedByTruongRoom, profileAvailable: true,
                                          labels: [.unqualified, .importedAdobeLCP, .otherMount, .userAssigned, .outsideCalibratedRange])
        #expect(LensStatusText.componentLine(labeled) == "applied by TruongRoom · unqualified · Adobe (imported by you) · other mount · user-assigned · outside calibrated range")
        // Every reason and every flag has its own words; none is empty or shared.
        let reasons = LensNotAppliedReason.allCases.map(LensStatusText.reasonText)
        #expect(Set(reasons).count == LensNotAppliedReason.allCases.count && reasons.allSatisfy { !$0.isEmpty })
        let flags = LensResolutionFlag.allCases.map(LensStatusText.flagText)
        #expect(Set(flags).count == LensResolutionFlag.allCases.count && flags.allSatisfy { !$0.isEmpty })
        #expect(LensStatusText.reasonText(.notInRecipe) == "not in this photo's edit (Apply Lens Defaults)")
        #expect(LensStatusText.reasonText(.disabledInRecipe) == "Enable Profile Corrections is off" && LensStatusText.reasonText(.amountZero) == "amount is 0")
        #expect(!LensStatusText.statusOnlyNote.contains("does not apply"), "S17b applies corrections")
    }

    @Test("Profile line, confirmation text and the machine-readable lens value")
    func profileAndConfirmation() {
        let exact = Self.candidate("Sigma 17-40mm F1.8 DC | Art 025")
        #expect(LensStatusText.profileLine(Self.report(.exact(exact))) == "Lensfun bbd4332a (bundled, CC BY-SA 3.0) · calibration crop 1.6")
        #expect(LensStatusText.profileLine(Self.report(.noEntry)) == nil)
        #expect(LensStatusText.lensValue(Self.report(.exact(exact))) == "outcome=exact source=lensfunExact mount=native alias=none candidates=1 database=available")
        let alias = Self.candidate("Sigma 56mm F1.4 DC DN | Contemporary 018", kind: .lensfunOtherMount, relation: .otherMount, alias: .otherMountSameOptics,
                                   mounts: ["Sony E", "Fujifilm X"], crop: 1.534, evidence: "One optical construction for every mount.", caveats: ["Vignetting is approximate."])
        #expect(LensStatusText.lensValue(Self.report(.candidatesNeedConfirmation([alias])))
            == "outcome=candidatesNeedConfirmation source=none mount=none alias=none candidates=1 database=available")
        let used = LensCandidate(
            id: alias.id, sourceKind: alias.sourceKind, sourceID: alias.sourceID, sourceVersion: alias.sourceVersion, maker: alias.maker, model: alias.model,
            mounts: alias.mounts, mountRelation: alias.mountRelation, aliasKind: alias.aliasKind, aliasEvidence: alias.aliasEvidence, confirmed: true,
            calibrationCrop: alias.calibrationCrop, cropUsable: true, components: alias.components, caveats: alias.caveats
        )
        #expect(LensStatusText.lensValue(Self.report(.confirmed(used)))
            == "outcome=confirmed source=lensfunOtherMount mount=otherMount alias=otherMount-sameOptics candidates=1 database=available")
        #expect(LensStatusText.confirmationTitle(alias) == "Use this other-mount profile for this lens?")
        let message = LensStatusText.confirmationMessage(alias, cameraMount: "Canon RF")
        #expect(message.contains("only for other mounts (Sony E, Fujifilm X), not for Canon RF") && message.contains("One optical construction for every mount."))
        #expect(message.contains("Vignetting is approximate.") && message.contains("stays labeled unqualified") && message.contains("Apply Lens Defaults then uses it"))
        let unverified = Self.candidate("Q", kind: .lensfunOtherMount, relation: .otherMount, alias: .otherMountUnverifiedOptics, mounts: ["Sony E"])
        #expect(LensStatusText.confirmationMessage(unverified, cameraMount: "Canon RF").contains("no evidence that the version for this camera's mount has the same optics"))
        let lcp = Self.candidate("YN", kind: .userLCP, mismatch: "it was calibrated on another camera body")
        #expect(LensStatusText.confirmationTitle(lcp) == "Use this imported profile for this lens?")
        #expect(LensStatusText.confirmationMessage(lcp, cameraMount: "Canon RF").contains("It does not match this camera exactly: it was calibrated on another camera body."))
        #expect(LensStatusText.sourceText(lcp) == "Adobe (imported by you) · abababab · used on this Mac only", "ADR-142 item 2")
    }

    @Test("Details: database and licence, match path, calibrated range, resolved terms, flags, disputes and the absence of Q02 evidence")
    func details() {
        let exact = Self.candidate("Sigma 17-40mm F1.8 DC | Art 025")
        let components = [
            LensComponentStatus(component: .distortion, state: .notApplied(.applicationNotBuilt), profileAvailable: true, labels: [.unqualified, .disputed],
                                dispute: "Camera JPEG +3.6%, database +5.7%."),
            LensComponentStatus(component: .vignetting, state: .notApplied(.applicationNotBuilt), profileAvailable: true, labels: [.unqualified]),
            LensComponentStatus(component: .chromaticAberration, state: .notApplied(.componentNotInProfile), profileAvailable: false, labels: []),
        ]
        let resolved = LensResolvedTerms(
            focalLength: 40, fNumber: 5.6, imageCrop: 1.613, distortion: LensResolvedDistortion(model: "ptlens", terms: [-0.00254, 0.02191, -0.00049], realFocal: 39.2448),
            chromaticAberration: nil, vignetting: LensResolvedVignetting(model: "pa", terms: [-0.2621, 0.3587, -0.2783]), flags: [.focusDistanceAssumed]
        )
        let lines = LensStatusText.details(Self.report(.exact(exact), components: components, resolved: resolved))
        let text = lines.joined(separator: "\n")
        #expect(lines[0] == "Lens database: lensfun-bbd4332a (Lensfun commit bbd4332a9ec5), CC-BY-SA-3.0; 57 files verified by SHA-256; 1569 lenses, 1057 cameras")
        #expect(text.contains("© the Lensfun contributors, CC BY-SA 3.0, included unmodified. No Lensfun program code is used."))
        #expect(text.contains("lens name in file: 17-40mm F1.8 DC | Art 025") && text.contains("focal length 40 mm; aperture f/5.6; 6960 × 4640"))
        #expect(text.contains("Camera in database: mount Canon RF, crop factor 1.613"))
        #expect(text.contains("Match: exact identity on the camera's own mount.") && text.contains("the numeric LensType is never used"))
        #expect(text.contains("Data: distortion 9, chromatic aberration 0, vignetting 43 samples; calibrated focal 17–40 mm, f/1.8–16"))
        #expect(text.contains("Resolved distortion: ptlens [-0.00254, 0.02191, -0.00049], real focal 39.2448 mm") && text.contains("Resolved vignetting: pa ["))
        #expect(text.contains("Flag: focus distance assumed far (the file records none)"))
        #expect(text.contains("Distortion: not applied: profile ready · unqualified · disputed"))
        #expect(text.contains("  Disputed: Camera JPEG +3.6%, database +5.7%."))
        #expect(text.contains("Qualification: no Q02 evidence. Every component is unqualified (no controlled captures)."))
        #expect(lines.contains(LensStatusText.statusOnlyNote) && lines.last?.contains("route B, provisional") == true)
        // Nothing in the details claims a correction or a qualification.
        #expect(!text.contains("applied by TruongRoom") && !text.contains(" qualified"))
        let unavailable = LensStatusText.details(Self.report(.noEntry, database: .unavailable(.integrityFailure, reason: "lens database file 3 of 57 differs from the manifest hash")))
        #expect(unavailable[0] == "Lens database unavailable (integrityFailure): lens database file 3 of 57 differs from the manifest hash")
        #expect(LensStatusText.number(1.613) == "1.613" && LensStatusText.number(40) == "40" && LensStatusText.number(5.6) == "5.6" && LensStatusText.number(0) == "0")
    }
}
