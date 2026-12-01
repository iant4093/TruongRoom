import Foundation
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging
import PhotoParsers
import Testing

private func shot(
    make: String? = "Testmaker", model: String? = "Testmaker Q1", lens: String?, focal: Double? = 35, aperture: Double? = 4,
    width: Int = 6000, height: Int = 4000
) -> LensShotIdentity {
    LensShotIdentity(cameraMake: make, cameraModel: model, lensModel: lens, focalLength: focal, fNumber: aperture, imageWidth: width, imageHeight: height)
}

private let decoderOff = LensCorrectionState(supported: false, enabled: false)

/// M-2 and the matcher's gates on the project-made synthetic database (S17a brief section 3).
@Suite("S17a LensMatcher")
struct S17LensMatcherTests {
    @Test("Camera identity: exactly one database camera by make and model, case-insensitive and whitespace-collapsed")
    func camera() throws {
        let loaded = try S17Lens.synthetic()
        guard case .found(let camera) = LensMatcher.camera(in: loaded.database, make: " testmaker ", model: "TESTMAKER   Q1") else {
            Issue.record("camera not found")
            return
        }
        #expect(camera.mount == "Testmount Q" && camera.cropFactor == 1.6)
        #expect(LensMatcher.camera(in: loaded.database, make: "Testmaker", model: "Q1") == .found(camera), "a localized model name is one of the camera's names")
        #expect(LensMatcher.camera(in: loaded.database, make: "Testmaker", model: "Q2") == .unidentified(.cameraNotInDatabase))
        #expect(LensMatcher.camera(in: loaded.database, make: "Other", model: "Testmaker Q1") == .unidentified(.cameraNotInDatabase))
        #expect(LensMatcher.camera(in: loaded.database, make: nil, model: "Testmaker Q1") == .unidentified(.noCameraData))
        #expect(LensMatcher.camera(in: loaded.database, make: "Testmaker", model: "  ") == .unidentified(.noCameraData))
        let twice = try S17Lens.synthetic(extraXML: [
            "<lensdatabase><camera><maker>Testmaker</maker><model>Testmaker Q1</model><variant>16:9</variant><mount>Testmount Q</mount><cropfactor>1.7</cropfactor></camera></lensdatabase>",
        ])
        #expect(LensMatcher.camera(in: twice.database, make: "Testmaker", model: "Testmaker Q1") == .unidentified(.cameraAmbiguous))
        #expect(LensMatcher.match(shot: shot(lens: "Testlens 20-60mm F2.8 Q"), loaded: twice).outcome == .unidentified(.cameraAmbiguous))
    }

    @Test("Native exact identity is the only automatic match; the maker name may be missing from the file's lens name")
    func native() throws {
        let loaded = try S17Lens.synthetic()
        for name in ["Testlens 20-60mm F2.8 Q", "20-60mm F2.8 Q", "testlens 20-60MM f2.8 q"] {
            let match = LensMatcher.match(shot: shot(lens: name), loaded: loaded)
            guard case .exact(let candidate) = match.outcome else {
                Issue.record("\(name): \(match.outcome.ledgerName)")
                continue
            }
            #expect(candidate.id == "lensfun-test|Testlens|Testlens 20-60mm F2.8 Q|Testmount Q")
            #expect(candidate.sourceKind == .lensfunExact && candidate.sourceID == "lensfun-test" && candidate.sourceVersion == String(repeating: "0", count: 40))
            #expect(candidate.mountRelation == .native && candidate.aliasKind == nil && candidate.isAutomatic && !candidate.confirmed && candidate.cropUsable)
            #expect(candidate.components == LensComponentAvailability(
                distortion: true, chromaticAberration: true, vignetting: true, focalRange: 20...60, apertureRange: 2.8...8, sampleCounts: [3, 2, 3]
            ))
            #expect(match.camera?.mount == "Testmount Q" && match.lenses[candidate.id]?.primaryModel == "Testlens 20-60mm F2.8 Q")
        }
        // Never a near name, a subset, another focal length or a missing word.
        for name in ["Testlens 20-60mm F2.8", "Testlens 20-60mm F2.8 Q II", "Testlens 20-70mm F2.8 Q", "20-60mm", "Testlens Q 20-60mm F2.8"] {
            #expect(LensMatcher.match(shot: shot(lens: name), loaded: loaded).outcome == .noEntry, "\(name)")
        }
        #expect(LensMatcher.match(shot: shot(lens: nil), loaded: loaded).outcome == .unidentified(.noLensModel))
        #expect(LensMatcher.match(shot: shot(lens: "   "), loaded: loaded).outcome == .unidentified(.noLensModel))
        #expect(LensMatcher.match(shot: shot(make: "Nokon", lens: "Testlens 20-60mm F2.8 Q"), loaded: loaded).outcome == .unidentified(.cameraNotInDatabase))
    }

    @Test("Mount gate: adapted and other-mount lenses are offered with their alias kind and never automatic; a confirmation makes exactly that one usable")
    func mountGate() throws {
        let loaded = try S17Lens.synthetic()
        // Adapted through a mount the camera's mount declares compatible.
        let adapted = LensMatcher.match(shot: shot(lens: "Testlens 50mm f/1.8", focal: 50), loaded: loaded)
        guard case .candidatesNeedConfirmation(let adaptedList) = adapted.outcome, let legacy = adaptedList.first, adaptedList.count == 1 else {
            Issue.record("adapted: \(adapted.outcome.ledgerName)")
            return
        }
        #expect(legacy.mountRelation == .adaptedViaCompat && legacy.aliasKind == nil && legacy.sourceKind == .lensfunOtherMount && !legacy.isAutomatic && legacy.cropUsable)

        // Other mount with manifest evidence: same optics.
        let name = "30mm F1.4 DN | Sample 01"
        let other = LensMatcher.match(shot: shot(lens: name, focal: 30, aperture: 1.4), loaded: loaded)
        guard case .candidatesNeedConfirmation(let list) = other.outcome, let alias = list.first, list.count == 1 else {
            Issue.record("other mount: \(other.outcome.ledgerName)")
            return
        }
        #expect(alias.id == "lensfun-test|Testlens|Testlens 30mm F1.4 DN | Sample 01|Testmount Q")
        #expect(alias.mountRelation == .otherMount && alias.aliasKind == .otherMountSameOptics && alias.aliasEvidence == "Invented evidence for the test alias.")
        #expect(alias.caveats == ["Vignetting is approximate."] && alias.sourceKind == .lensfunOtherMount && !alias.isAutomatic && !alias.confirmed)
        #expect(alias.mounts == ["Testmount Z"] && alias.calibrationCrop == 1.5 && alias.cropUsable, "1.6 ÷ 1.5 ≥ 0.96")
        #expect(other.outcome.selected == nil && other.outcome.candidates == [alias])

        // The user's confirmation of that candidate, and only that one.
        let confirmed = LensMatcher.match(shot: shot(lens: name, focal: 30, aperture: 1.4), loaded: loaded, confirmed: [alias.id])
        guard case .confirmed(let used) = confirmed.outcome else {
            Issue.record("confirmed: \(confirmed.outcome.ledgerName)")
            return
        }
        #expect(used.id == alias.id && used.confirmed && !used.isAutomatic && used.aliasKind == .otherMountSameOptics)
        #expect(LensMatcher.match(shot: shot(lens: name), loaded: loaded, confirmed: ["lensfun-test|Testlens|another|Testmount Q"]).outcome.selected == nil,
                "another lens's confirmation does not apply")

        // Other mount without evidence: optics unverified. Its calibration (crop 2.0) does not cover a crop 1.6 sensor.
        let unverified = LensMatcher.match(shot: shot(lens: "Testlens 85mm F1.8 Z", focal: 85), loaded: loaded)
        guard case .candidatesNeedConfirmation(let unverifiedList) = unverified.outcome, let tele = unverifiedList.first else {
            Issue.record("unverified: \(unverified.outcome.ledgerName)")
            return
        }
        #expect(tele.aliasKind == .otherMountUnverifiedOptics && tele.aliasEvidence == nil && !tele.cropUsable && tele.caveats.count == 1)
        let forced = LensMatcher.match(shot: shot(lens: "Testlens 85mm F1.8 Z", focal: 85), loaded: loaded, confirmed: [tele.id])
        #expect(forced.outcome.selected == nil, "a calibration that does not cover the sensor is never used, even if confirmed")

        // The alias is for one camera mount only: on the lens's own mount the same lens is native, but its
        // calibration (crop 1.5) does not cover the full-frame body, so it is not automatic there either.
        let onZ = LensMatcher.match(shot: shot(model: "Testmaker Z5", lens: name, focal: 30), loaded: loaded)
        guard case .candidatesNeedConfirmation(let zList) = onZ.outcome, let z = zList.first else {
            Issue.record("on Z: \(onZ.outcome.ledgerName)")
            return
        }
        #expect(z.mountRelation == .native && z.aliasKind == nil && !z.cropUsable && !z.isAutomatic)
    }

    @Test("Two native entries with the same identity are ambiguous: the user chooses, nothing is applied by itself")
    func ambiguous() throws {
        let duplicate = "<lensdatabase><lens><maker>Testlens</maker><model>Testlens 20-60mm F2.8 Q</model><mount>Testmount Q</mount><cropfactor>1.6</cropfactor>"
            + "<calibration><distortion model=\"poly3\" focal=\"20\" k1=\"0.01\"/></calibration></lens></lensdatabase>"
        let loaded = try S17Lens.synthetic(extraXML: [duplicate])
        let match = LensMatcher.match(shot: shot(lens: "20-60mm F2.8 Q"), loaded: loaded)
        guard case .ambiguous(let candidates) = match.outcome else {
            Issue.record("expected ambiguous: \(match.outcome.ledgerName)")
            return
        }
        #expect(candidates.map(\.id) == ["lensfun-test|Testlens|Testlens 20-60mm F2.8 Q|Testmount Q", "lensfun-test|Testlens|Testlens 20-60mm F2.8 Q|Testmount Q#2"])
        #expect(match.outcome.selected == nil && match.lenses.count == 2)
    }

    @Test("Imported LCP: automatic only for exactly this camera and sensor format; otherwise offered with the body difference stated")
    func importedProfiles() throws {
        let loaded = try S17Lens.synthetic()
        let sameBody = ImportedLensProfile(fileHash: String(repeating: "ab", count: 32), profile: try LCPReader.parse(try S17Lens.seed("lcp", "01-elements.lcp")))
        let otherBody = ImportedLensProfile(fileHash: String(repeating: "cd", count: 32), profile: try LCPReader.parse(try S17Lens.seed("lcp", "04-packet-extras.lcp")))
        let imported = [sameBody, otherBody]

        let exact = LensMatcher.match(shot: shot(lens: "TL 75mm F1.2", focal: 75, aperture: 1.2), loaded: loaded, imported: imported)
        guard case .exact(let candidate) = exact.outcome else {
            Issue.record("same body: \(exact.outcome.ledgerName)")
            return
        }
        #expect(candidate.sourceKind == .userLCP && candidate.sourceID == "userLCP" && candidate.id == "userLCP|abababababababab|Testmount Q")
        #expect(candidate.bodyMismatch == nil && candidate.isAutomatic && candidate.model == "Testlens 75mm F1.2" && candidate.calibrationCrop == 1.6)
        #expect(candidate.components.distortion && candidate.components.vignetting && candidate.components.chromaticAberration)
        #expect(candidate.components.focalRange == 75...75 && candidate.components.sampleCounts == [2, 1, 2])
        // The pretty name matches too; a different frame size alone is not a body difference.
        let pretty = LensMatcher.match(shot: shot(lens: "Testlens 75mm F1.2", focal: 75, width: 6960, height: 4640), loaded: loaded, imported: imported)
        #expect(pretty.outcome.selected?.id == candidate.id && pretty.outcome.selected?.bodyMismatch == nil)

        // ADR-142 item 10 (A6): another body of the same make whose profile records its sensor format (crop 1.5 here) is
        // applied automatically, scaled to this sensor, with the difference stated as a caveat (it was only offered before).
        let crossFormat = LensMatcher.match(shot: shot(lens: "Testlens 33mm F1.4 Sample", focal: 33, aperture: 2), loaded: loaded, imported: imported)
        guard case .exact(let other) = crossFormat.outcome else {
            Issue.record("other body, recorded format: \(crossFormat.outcome.ledgerName)")
            return
        }
        #expect(other.bodyMismatch == nil && other.isAutomatic && other.cropUsable && other.sourceKind == .userLCP && other.components.apertureRange != nil)
        #expect(other.caveats.contains { $0.contains("sensor crop 1.500") && $0.contains("scaled to this sensor") }, "\(other.caveats)")
        // Another make is still a body difference: only offered, and confirming it selects it.
        let otherMake = LensMatcher.match(shot: shot(make: "Othermaker", model: "Othermaker Q1", lens: "Testlens 33mm F1.4 Sample", focal: 33, aperture: 2),
                                          loaded: loaded, imported: imported)
        if case .candidatesNeedConfirmation(let list) = otherMake.outcome, let offered = list.first {
            let mismatch = try #require(offered.bodyMismatch)
            #expect(mismatch.contains("another camera body") && mismatch.contains("4000 × 2667"), "\(mismatch)")
            let confirmed = LensMatcher.match(shot: shot(make: "Othermaker", model: "Othermaker Q1", lens: "Testlens 33mm F1.4 Sample", focal: 33, aperture: 2),
                                              loaded: loaded, imported: imported, confirmed: [offered.id])
            #expect(confirmed.outcome.selected?.confirmed == true)
        } else {
            #expect(otherMake.outcome.selected == nil || otherMake.outcome.selected?.sourceKind != .userLCP, "another make is never automatic: \(otherMake.outcome.ledgerName)")
        }
        // Without the import nothing matches: there is no near-name substitute.
        #expect(LensMatcher.match(shot: shot(lens: "Testlens 33mm F1.4 Sample"), loaded: loaded).outcome == .noEntry)
    }
}

/// Section 7 of the S17 brief: who corrects each component, under which label, and never twice.
@Suite("S17a lens correction status")
struct S17CorrectionStatusTests {
    func report(
        _ identity: LensShotIdentity, decoder: LensCorrectionState? = decoderOff, raw: Bool = true, renderable: Bool = true, confirmed: Set<String> = [],
        graph: Set<LensComponent> = [], imported: [ImportedLensProfile] = []
    ) throws -> LensCorrectionReport {
        let loaded = try S17Lens.synthetic()
        // S17b: "applied in the graph" is the photo's own edit: the exact match resolved into its
        // recipe, enabled, with the amount of every component outside `graph` at 0.
        var recipeLens = LensProfileValues.identity
        if !graph.isEmpty {
            let match = LensMatcher.match(shot: identity, loaded: loaded, imported: imported, confirmed: confirmed)
            let selected = try #require(match.outcome.selected)
            let lens = try #require(match.lenses[selected.id])
            let camera = try #require(match.camera)  // (no #require inside #require)
            let assignment = try #require(LensProfileResolver.lensfunAssignment(
                lens: lens, mountRelation: selected.mountRelation, sourceVersion: loaded.source.version, imageCrop: camera.cropFactor,
                orientation: .up, shot: .exif(identity), selection: .auto
            ))
            recipeLens = LensProfileValues.identity.with(assignment, enable: true)
            for field in LensScaleField.allCases where !graph.contains(field.component) { recipeLens = recipeLens.with(field, 0) }
        }
        return LensCorrectionStatusBuilder.report(
            request: LensStatusRequest(
                shot: identity, decoder: decoder, providerKind: raw ? .raw : .rendered, sourceRenderable: renderable, confirmedCandidateIDs: confirmed,
                recipeLens: recipeLens
            ),
            loaded: loaded, databaseStatus: loaded.status, imported: imported
        )
    }

    @Test("A photo without a lens edit reads 'not in this photo's edit' (S17b); labels come from the manifest's evidence and disputes")
    func labels() throws {
        let zoom = try report(shot(lens: "Testlens 20-60mm F2.8 Q", focal: 35, aperture: 4))
        #expect(zoom.outcome.ledgerName == "exact" && zoom.cameraMount == "Testmount Q" && zoom.cameraCrop == 1.6 && zoom.database.isAvailable)
        #expect(zoom.components.map(\.component) == [.distortion, .vignetting, .chromaticAberration])
        #expect(zoom.components.allSatisfy { $0.state == .notApplied(.notInRecipe) && $0.profileAvailable })
        // The synthetic manifest disputes distortion and holds a qualified row for vignetting on this body.
        let distortion = try #require(zoom.status(.distortion))
        #expect(distortion.labels == [.unqualified, .disputed] && distortion.dispute == "Two invented measurements disagree.")
        #expect(zoom.status(.vignetting)?.labels == [.qualified] && zoom.status(.chromaticAberration)?.labels == [.unqualified])
        #expect(zoom.hasQualificationEvidence)
        // The qualified row is for this body and its focal range only.
        let outside = try report(shot(lens: "Testlens 20-60mm F2.8 Q", focal: 80, aperture: 2.8))
        #expect(outside.status(.vignetting)?.labels == [.unqualified, .outsideCalibratedRange])
        #expect(outside.status(.distortion)?.labels == [.unqualified, .disputed, .outsideCalibratedRange])
        #expect(outside.status(.chromaticAberration)?.labels == [.unqualified, .outsideCalibratedRange] && !outside.hasQualificationEvidence)
        // A recipe that corrects a component in the graph (S17b) reads "applied by TruongRoom".
        let applied = try report(shot(lens: "Testlens 20-60mm F2.8 Q"), graph: [.distortion])
        #expect(applied.status(.distortion)?.state == .appliedByTruongRoom && applied.status(.vignetting)?.state == .notApplied(.amountZero))
        // A component the profile lacks.
        let prime = try report(shot(lens: "Testlens 8mm Fish", focal: 8))
        #expect(prime.status(.distortion)?.state == .notApplied(.notInRecipe) && prime.status(.distortion)?.labels == [.unqualified])
        #expect(prime.status(.vignetting) == LensComponentStatus(component: .vignetting, state: .notApplied(.componentNotInProfile), profileAvailable: false, labels: []))
        #expect(prime.status(.chromaticAberration)?.state == .notApplied(.componentNotInProfile))
    }

    @Test("Never a double correction: the decoder's own correction, an unknown source, or a missing inspection decide before any profile")
    func decoderGate() throws {
        let identity = shot(lens: "Testlens 20-60mm F2.8 Q")
        let decoderApplied = try report(identity, decoder: LensCorrectionState(supported: true, enabled: true), graph: [.distortion])
        // ADR-101.4: built-in correction covers distortion and lateral CA; vignetting stays the profile's to apply.
        #expect([LensComponent.distortion, .chromaticAberration].allSatisfy {
            decoderApplied.status($0)?.state == .appliedByDecoder && decoderApplied.status($0)?.labels.isEmpty == true
        }, "even a recipe that asks for it")
        #expect(decoderApplied.status(.vignetting)?.state != .appliedByDecoder)
        #expect(decoderApplied.outcome.ledgerName == "exact", "the lens is still identified")
        let supportedOff = try report(identity, decoder: LensCorrectionState(supported: true, enabled: false))
        #expect(supportedOff.components.allSatisfy { $0.state == .notApplied(.notInRecipe) })
        let notRaw = try report(identity, raw: false)
        #expect(notRaw.components.allSatisfy { $0.state == .unknown && $0.labels.isEmpty })
        // Batch B1-C: the request's default is the honest one. A caller that does not state that
        // the file is a camera RAW gets "unknown" (never corrected twice), not a correctable component.
        let unstated = LensStatusRequest(shot: identity, decoder: decoderOff)
        #expect(!unstated.sourceIsRaw && LensCorrectionStatusBuilder.decoderState(unstated, .distortion) == .unknown)
        let stated = LensStatusRequest(shot: identity, decoder: decoderOff, providerKind: .raw)
        #expect(LensComponent.allCases.allSatisfy { LensCorrectionStatusBuilder.decoderState(stated, $0) == nil })
        let waiting = try report(identity, decoder: nil)
        #expect(waiting.components.allSatisfy { $0.state == .notApplied(.awaitingInspection) })
        let offline = try report(identity, decoder: nil, renderable: false)
        #expect(offline.components.allSatisfy { $0.state == .notApplied(.sourceNotRendered) })
    }

    @Test("Without a selected profile every component says why: no profile, not identified, needs confirmation, ambiguous, not covered, database unavailable")
    func reasons() throws {
        let unknown = try report(shot(lens: "Unknown 12mm F1.4"))
        #expect(unknown.components.allSatisfy { $0.state == .notApplied(.noProfile) && !$0.profileAvailable && $0.labels.isEmpty })
        let noLens = try report(shot(lens: nil, focal: nil, aperture: nil))
        #expect(noLens.components.allSatisfy { $0.state == .notApplied(.lensUnidentified) })
        let noCamera = try report(shot(make: "Nokon", lens: "x"))
        #expect(noCamera.components.allSatisfy { $0.state == .notApplied(.lensUnidentified) })
        let name = "Testlens 30mm F1.4 DN | Sample 01"
        let offered = try report(shot(lens: name, focal: 30, aperture: 1.4))
        #expect(offered.components.allSatisfy { $0.state == .notApplied(.needsConfirmation) && $0.labels.isEmpty } && offered.resolved == nil)
        let id = try #require(offered.outcome.candidates.first?.id)
        let confirmed = try report(shot(lens: name, focal: 30, aperture: 1.4), confirmed: [id])
        #expect(confirmed.outcome.ledgerName == "confirmed")
        #expect(confirmed.components.allSatisfy { $0.state == .notApplied(.notInRecipe) && $0.labels == [.unqualified, .otherMount, .userAssigned] })
        let uncovered = try report(shot(lens: "Testlens 85mm F1.8 Z", focal: 85))
        #expect(uncovered.components.allSatisfy { $0.state == .notApplied(.calibrationDoesNotCoverSensor) })
        let adapted = try report(shot(lens: "Testlens 50mm f/1.8", focal: 50))
        let adaptedID = try #require(adapted.outcome.candidates.first?.id)
        let adaptedConfirmed = try report(shot(lens: "Testlens 50mm f/1.8", focal: 50), confirmed: [adaptedID])
        #expect(adaptedConfirmed.status(.distortion)?.labels == [.unqualified, .userAssigned], "an adapted lens is not an other-mount alias")

        let unavailable = LensCorrectionStatusBuilder.report(
            request: LensStatusRequest(shot: shot(lens: name), decoder: decoderOff, providerKind: .raw), loaded: nil,
            databaseStatus: .unavailable(.integrityFailure, reason: "test")
        )
        #expect(unavailable.components.allSatisfy { $0.state == .notApplied(.databaseUnavailable) } && unavailable.outcome == .noEntry && !unavailable.database.isAvailable)
    }

    @Test("Resolved terms for the details: interpolated at the shot's focal length and aperture, with every assumption flagged")
    func resolved() throws {
        let terms = try #require(try report(shot(lens: "Testlens 20-60mm F2.8 Q", focal: 27.5, aperture: 5.6)).resolved)
        #expect(terms.focalLength == 27.5 && terms.fNumber == 5.6 && terms.imageCrop == 1.6)
        let distortion = try #require(terms.distortion)
        #expect(distortion.model == "ptlens" && distortion.terms.count == 3 && abs(distortion.terms[0] - 0.0077954545454545455) < 1e-12)
        #expect(terms.chromaticAberration?.model == "poly3" && terms.chromaticAberration?.terms.count == 6 && terms.vignetting?.model == "pa")
        #expect(terms.flags == [.focusDistanceAssumed])
        let outside = try #require(try report(shot(lens: "Testlens 20-60mm F2.8 Q", focal: 80, aperture: 1.0)).resolved)
        #expect(Set(outside.flags) == [.distortionOutsideCalibratedRange, .chromaticAberrationOutsideCalibratedRange, .focusDistanceAssumed, .vignettingNoNearbySample])
        #expect(outside.vignetting == nil && outside.distortion?.terms == [0, 0.008, -0.003])
        let noShot = try #require(try report(shot(lens: "Testlens 20-60mm F2.8 Q", focal: nil, aperture: nil)).resolved)
        #expect(noShot.flags == [.noFocalLength] && noShot.distortion == nil)
        let noAperture = try #require(try report(shot(lens: "Testlens 20-60mm F2.8 Q", focal: 20, aperture: nil)).resolved)
        #expect(noAperture.flags == [.noAperture] && noAperture.vignetting == nil && noAperture.distortion != nil)
    }

    @Test("An imported LCP is labeled imported and unqualified; its resolution is flagged convention-unverified")
    func importedLabels() throws {
        let profile = ImportedLensProfile(fileHash: String(repeating: "cd", count: 32), profile: try LCPReader.parse(try S17Lens.seed("lcp", "04-packet-extras.lcp")))
        let identity = shot(lens: "Testlens 33mm F1.4 Sample", focal: 33, aperture: 2)
        // ADR-142 item 10 (A6): this profile (same make, recorded sensor crop 1.5) is applied automatically, scaled to the
        // camera's sensor; before A6 it was only offered and needed the user's confirmation.
        let confirmed = try report(identity, imported: [profile])
        #expect(confirmed.outcome.ledgerName == "exact", "\(confirmed.outcome.ledgerName)")
        // Batch B1-H: S17b labels a component whose shot lies outside the profile's calibrated range (here vignetting at
        // f/2), with the matching resolution flag; every other label is S17a's (no user assignment: it is automatic).
        let outside = confirmed.resolved?.flags.contains(.vignettingOutsideCalibratedRange) == true
        #expect(confirmed.components.allSatisfy {
            $0.state == .notApplied(.notInRecipe) && $0.labels == [.unqualified, .importedAdobeLCP]
                + ($0.component == .vignetting && outside ? [.outsideCalibratedRange] : [])
        }, "\(confirmed.components.map { "\($0.component): \($0.state) \($0.labels)" })")
        // S17b resolves imported LCPs (convention observed on the user's profiles; still flagged unverified).
        #expect(confirmed.resolved?.flags.contains(.lcpConventionUnverified) == true)
    }
}

/// DB-1 and M-1 with the pinned Lensfun database through the production store.
@Suite("S17a pinned database: bundle hashes and kit coverage", .serialized)
struct S17PinnedDatabaseTests {
    /// The kit's identities as the files record them (document 11; the lens names are the EXIF
    /// `LensModel` strings already recorded there). Frames are the cameras' full sizes.
    static let r7 = (make: "Canon", model: "Canon EOS R7", width: 6960, height: 4640)

    static func kit(_ lens: String?, focal: Double?, aperture: Double?, model: String = r7.model, width: Int = r7.width, height: Int = r7.height) -> LensShotIdentity {
        LensShotIdentity(cameraMake: r7.make, cameraModel: model, lensModel: lens, focalLength: focal, fNumber: aperture, imageWidth: width, imageHeight: height)
    }

    static func report(_ identity: LensShotIdentity, confirmed: Set<String> = [], imported: [ImportedLensProfile] = []) throws -> LensCorrectionReport {
        let loaded = try #require(S17Lens.pinned)
        return LensCorrectionStatusBuilder.report(
            request: LensStatusRequest(shot: identity, decoder: decoderOff, providerKind: .raw, confirmedCandidateIDs: confirmed), loaded: loaded,
            databaseStatus: loaded.status, imported: imported
        )
    }

    @Test("DB-1: the store verifies all 57 manifest hashes and loads 1,569 lenses; a changed, missing or extra-large file is a typed failure with nothing loaded",
          .enabled(if: S17Lens.pinnedFolder != nil, "needs the pinned database: Scripts/fetch-lens-database.sh (NOT RUN otherwise)"))
    func store() throws {
        let resources = try S17Lens.bundleLikeResources()
        defer { try? FileManager.default.removeItem(at: resources) }
        let loaded = try LensDatabaseStore.load(resources: resources)
        #expect(loaded.status == .available(sourceID: "lensfun-bbd4332a", version: "bbd4332a9ec566fd9aa548c9e0d8ced238c56261", license: "CC-BY-SA-3.0",
                                            fileCount: 57, lensCount: 1569, cameraCount: 1057))
        #expect(loaded.database.fileCount == 56 && loaded.database.mounts.count == 52)

        func failure() -> PhotoError? {
            do throws(PhotoError) {
                _ = try LensDatabaseStore.load(resources: resources)
                return nil
            } catch {
                return error
            }
        }
        // One changed byte in one file (same size): the hash no longer matches.
        let victim = resources.appending(path: "LensDatabase/lensfun-bbd4332a/contax.xml")
        let original = try Data(contentsOf: victim)
        var changed = original
        changed[changed.count / 2] ^= 0x01
        try changed.write(to: victim)
        #expect(failure()?.code == .integrityFailure)
        // A truncated file, then a missing file.
        try original.prefix(100).write(to: victim)
        #expect(failure()?.code == .integrityFailure)
        try FileManager.default.removeItem(at: victim)
        #expect(failure()?.code == .integrityFailure)
        try original.write(to: victim)
        #expect(failure() == nil, "restored")
        // The non-XML file is hashed too.
        let stamp = resources.appending(path: "LensDatabase/lensfun-bbd4332a/timestamp.txt")
        let stampBytes = try Data(contentsOf: stamp)
        try Data("0000000000\n".utf8).write(to: stamp)
        #expect(failure()?.code == .integrityFailure)
        try stampBytes.write(to: stamp)
        // A manifest that fails its own rules, and no database at all.
        let manifest = resources.appending(path: "ProfileManifests/lens-profiles.json")
        let manifestBytes = try Data(contentsOf: manifest)
        try Data("{}".utf8).write(to: manifest)
        #expect(failure()?.code == .integrityFailure)
        try manifestBytes.write(to: manifest)
        try FileManager.default.removeItem(at: resources.appending(path: "LensDatabase", directoryHint: .isDirectory))
        #expect(failure()?.code == .missingProfile)
        try FileManager.default.removeItem(at: manifest)
        #expect(failure()?.code == .missingProfile)
    }

    @Test("DB-1: the service loads once off the caller, reports the status, and reports a missing database as unavailable without guessing",
          .enabled(if: S17Lens.pinnedFolder != nil, "needs the pinned database: Scripts/fetch-lens-database.sh (NOT RUN otherwise)"))
    func service() async throws {
        let resources = try S17Lens.bundleLikeResources()
        defer { try? FileManager.default.removeItem(at: resources) }
        let provider = LensProfileProvider(resources: resources)
        let request = LensStatusRequest(shot: Self.kit("17-40mm F1.8 DC | Art 025", focal: 40, aperture: 5.6), decoder: decoderOff,
                                        providerKind: .raw)
        async let first = provider.report(for: request)
        async let second = provider.report(for: request)
        let reports = await [first, second]
        #expect(reports[0] == reports[1] && reports[0].outcome.ledgerName == "exact" && reports[0].database.isAvailable)
        let loadedStatus = await provider.databaseStatus()
        #expect(loadedStatus.isAvailable)

        let missing = LensProfileProvider(resources: resources.appending(path: "nothing-here", directoryHint: .isDirectory))
        let status = await missing.databaseStatus()
        #expect(status == .unavailable(.missingProfile, reason: "the lens profile manifest is not in this build"))
        let report = await missing.report(for: request)
        #expect(report.components.allSatisfy { $0.state == .notApplied(.databaseUnavailable) } && report.outcome.selected == nil)
        let none = LensProfileProvider(resources: nil)
        let noneStatus = await none.databaseStatus()
        #expect(noneStatus == .unavailable(.missingProfile, reason: "this build has no lens database"))
    }

    @Test("M-1 and C-7: the kit's outcomes are exactly as recorded — two exact matches, one other-mount alias after confirmation, no entry for the 12mm and the YN33, the Viltrox unidentified; nothing is qualified",
          .enabled(if: S17Lens.pinned != nil, "needs the pinned database: Scripts/fetch-lens-database.sh (NOT RUN otherwise)"))
    func kitCoverage() throws {
        var evidence: [[String: Any]] = []
        func record(_ name: String, _ report: LensCorrectionReport) {
            evidence.append([
                "lens": name, "outcome": report.outcome.ledgerName,
                "components": report.components.map { ["component": $0.component.rawValue, "state": $0.state.ledgerName, "labels": $0.labels.map(\.rawValue)] },
                "candidates": report.outcome.candidates.map { ["id": $0.id, "mountRelation": $0.mountRelation.rawValue, "aliasKind": $0.aliasKind?.rawValue ?? "none",
                                                               "cropUsable": $0.cropUsable, "calibrationCrop": $0.calibrationCrop] },
            ])
        }

        // 1. RF 100-400: exact, native, all three components, exact samples at 100 mm f/5.6.
        let rf = try Self.report(Self.kit("RF100-400mm F5.6-8 IS USM", focal: 100, aperture: 5.6))
        record("RF100-400mm F5.6-8 IS USM", rf)
        guard case .exact(let rfCandidate) = rf.outcome else {
            Issue.record("RF100-400: \(rf.outcome.ledgerName)")
            return
        }
        #expect(rfCandidate.model == "Canon RF 100-400mm F5.6-8 IS USM" && rfCandidate.sourceKind == .lensfunExact && rfCandidate.calibrationCrop == 1.0 && rfCandidate.cropUsable)
        #expect(rfCandidate.components.sampleCounts == [6, 6, 72] && rfCandidate.components.focalRange == 100...400)
        #expect(rf.cameraMount == "Canon RF" && rf.cameraCrop == 1.613)
        #expect(rf.components.allSatisfy { $0.state == .notApplied(.notInRecipe) && $0.labels == [.unqualified] })
        let rfTerms = try #require(rf.resolved)
        #expect(rfTerms.distortion?.model == "ptlens" && abs((rfTerms.distortion?.realFocal ?? 0) - 99.3) < 1e-9)
        #expect(rfTerms.distortion?.terms == [0.002, 0.003, 0.002] && rfTerms.chromaticAberration?.terms == [1.0001631, 0.9999122, 0, 0, 0, 0])
        #expect(rfTerms.vignetting?.terms == [-0.3962542, -0.4670686, 0.2963215] && rfTerms.flags == [.focusDistanceAssumed])

        // 2. Sigma 17-40: exact, native; distortion disputed; no lateral CA data.
        let sigma = try Self.report(Self.kit("17-40mm F1.8 DC | Art 025", focal: 40, aperture: 5.6))
        record("17-40mm F1.8 DC | Art 025", sigma)
        guard case .exact(let sigmaCandidate) = sigma.outcome else {
            Issue.record("17-40: \(sigma.outcome.ledgerName)")
            return
        }
        #expect(sigmaCandidate.model == "Sigma 17-40mm F1.8 DC | Art 025" && sigmaCandidate.calibrationCrop == 1.6 && sigmaCandidate.components.sampleCounts == [9, 0, 43])
        let sigmaDistortion = try #require(sigma.status(.distortion))
        #expect(sigmaDistortion.state == .notApplied(.notInRecipe) && sigmaDistortion.labels == [.unqualified, .disputed])
        #expect(sigmaDistortion.dispute?.contains("+3.6%") == true && sigmaDistortion.dispute?.contains("+5.7%") == true)
        #expect(sigma.status(.vignetting)?.labels == [.unqualified] && sigma.status(.vignetting)?.state == .notApplied(.notInRecipe))
        #expect(sigma.status(.chromaticAberration) == LensComponentStatus(component: .chromaticAberration, state: .notApplied(.componentNotInProfile), profileAvailable: false, labels: []))
        let sigmaTerms = try #require(sigma.resolved)
        #expect(sigmaTerms.distortion?.terms == [-0.00254, 0.02191, -0.00049] && sigmaTerms.chromaticAberration == nil)
        let sigmaVignetting = try #require(sigmaTerms.vignetting)
        for (value, expected) in zip(sigmaVignetting.terms, [-0.2621031680853759, 0.3586990259630597, -0.27831812107910786]) {
            #expect(abs(value - expected) < 1e-12, "independent Python value")
        }

        // 3. Sigma 12mm: no entry. 4. Yongnuo 33 R: no entry (the S version is a different model).
        for name in ["12mm F1.4 DC | Contemporary 025", "YN33mm F/1.4R DA DSM"] {
            let report = try Self.report(Self.kit(name, focal: name.hasPrefix("12") ? 12 : 33, aperture: 2))
            record(name, report)
            #expect(report.outcome == .noEntry && report.components.allSatisfy { $0.state == .notApplied(.noProfile) && $0.labels.isEmpty }, "\(name)")
        }

        // 5. Sigma 56mm on the R10: only other mounts; offered as a same-optics alias; used after confirmation, labeled.
        let r10 = Self.kit("56mm F1.4 DC DN | Contemporary 018", focal: 56, aperture: 1.4, model: "Canon EOS R10", width: 6000, height: 4000)
        let offered = try Self.report(r10)
        record("56mm F1.4 DC DN | Contemporary 018", offered)
        guard case .candidatesNeedConfirmation(let list) = offered.outcome, let alias = list.first, list.count == 1 else {
            Issue.record("56mm: \(offered.outcome.ledgerName)")
            return
        }
        #expect(alias.id == "lensfun-bbd4332a|Sigma|Sigma 56mm F1.4 DC DN | Contemporary 018|Canon RF")
        #expect(alias.mountRelation == .otherMount && alias.aliasKind == .otherMountSameOptics && alias.aliasEvidence != nil && !alias.mounts.contains("Canon RF"))
        #expect(alias.calibrationCrop == 1.534 && alias.cropUsable && !alias.isAutomatic && alias.sourceKind == .lensfunOtherMount && alias.caveats.count == 2)
        #expect(offered.components.allSatisfy { $0.state == .notApplied(.needsConfirmation) && $0.labels.isEmpty }, "never applied by itself")
        let confirmed = try Self.report(r10, confirmed: [alias.id])
        record("56mm F1.4 DC DN | Contemporary 018 (confirmed)", confirmed)
        #expect(confirmed.outcome.ledgerName == "confirmed" && confirmed.outcome.selected?.id == alias.id)
        #expect(confirmed.components.allSatisfy { $0.state == .notApplied(.notInRecipe) && $0.labels == [.unqualified, .otherMount, .userAssigned] })
        #expect(confirmed.resolved?.distortion?.terms == [0.012824, -0.02162, 0.033466] && confirmed.resolved?.vignetting?.terms == [-1.5310806, 1.2353243, -0.4740154])
        // The confirmation is for that lens on that mount only.
        let unaffected = try Self.report(Self.kit("17-40mm F1.8 DC | Art 025", focal: 40, aperture: 5.6), confirmed: [alias.id])
        #expect(unaffected.outcome.ledgerName == "exact")

        // 6. Viltrox 75mm: no lens data in the file.
        let viltrox = try Self.report(Self.kit(nil, focal: nil, aperture: nil))
        record("(no lens data)", viltrox)
        #expect(viltrox.outcome == .unidentified(.noLensModel) && viltrox.components.allSatisfy { $0.state == .notApplied(.lensUnidentified) })

        // C-7: no component anywhere is "qualified" while the manifest holds no Q02 row.
        let loaded = try #require(S17Lens.pinned)
        #expect(loaded.manifest.qualification.isEmpty)
        for report in [rf, sigma, offered, confirmed, viltrox] {
            #expect(!report.hasQualificationEvidence && !report.components.contains { $0.labels.contains(.qualified) })
        }
        // The literal EXIF strings equal no database model: identity needs the canonical words.
        let literal = ["RF100-400mm F5.6-8 IS USM", "17-40mm F1.8 DC | Art 025", "12mm F1.4 DC | Contemporary 025", "56mm F1.4 DC DN | Contemporary 018", "YN33mm F/1.4R DA DSM"]
        #expect(literal.filter { name in loaded.database.lenses.contains { $0.models.contains { $0.value == name } } }.isEmpty)
        try S17Lens.writeEvidence(["kit": evidence, "database": "lensfun-bbd4332a", "qualificationRows": loaded.manifest.qualification.count], name: "s17a-M1-kit-outcomes.json")
    }

    /// The user's own private LCP files (`research-fixtures/lens-profiles/…/local/`, Git-ignored):
    /// read only here, only when `Scripts/test-unit.sh --s17-user-lcp <folder>` names the folder.
    /// Nothing from the files is asserted against committed numbers, and the evidence holds only
    /// counts and outcomes.
    static let userLCPFolder = ProcessInfo.processInfo.environment["TR_S17_USER_LCP"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }

    @Test("LOCAL ONLY: the user's own YN33 LCP files parse and match the YN33's lens name exactly; the RAW profile (recorded crop 1.485) applies automatically with the format caveat (A6), the non-RAW one is only offered; imported, unqualified",
          .enabled(if: S17PinnedDatabaseTests.userLCPFolder != nil && S17Lens.pinned != nil, "needs --s17-user-lcp <folder> and the pinned database (NOT RUN otherwise)"))
    func userLCP() throws {
        let folder = try #require(Self.userLCPFolder)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).filter { $0.lowercased().hasSuffix(".lcp") }.sorted()
        try #require(!names.isEmpty, "no .lcp file in the folder")
        var imported: [ImportedLensProfile] = []
        var files: [[String: Any]] = []
        for name in names {
            let bytes = [UInt8](try Data(contentsOf: folder.appending(path: name)))
            let profile = try LCPReader.parse(bytes)
            imported.append(ImportedLensProfile(fileHash: LensDatabaseStore.hex(ParserSHA256.digest(bytes)), profile: profile))
            files.append([
                "subProfiles": profile.subProfiles.count, "distortion": profile.hasDistortion, "vignetting": profile.hasVignetting,
                "chromaticAberration": profile.hasChromaticAberration, "rawProfile": profile.isCameraRawProfile.map { $0 ? "true" : "false" } ?? "absent",
                "issueCount": profile.subProfiles.map(\.issues.count).reduce(0, +), "focalLengthCount": profile.focalLengths.count,
                "apertureCount": profile.fNumbers.count, "imageCentreYBand": Self.centreBand(profile),
            ])
            #expect(profile.hasDistortion && !profile.subProfiles.isEmpty)
        }
        let identity = Self.kit("YN33mm F/1.4R DA DSM", focal: 33, aperture: 2)
        // ADR-142 item 10 (A6): the RAW profile records its calibration sensor (crop 1.485), so it applies automatically,
        // scaled to the R7, with the format caveat; the non-RAW profile stays a body difference (only offered).
        let confirmed = try Self.report(identity, imported: imported)
        let rawIndex = imported.firstIndex { $0.profile.isCameraRawProfile == true } ?? 0
        guard case .exact(let chosen) = confirmed.outcome else {
            Issue.record("YN33 with the user's LCP: \(confirmed.outcome.ledgerName)")
            return
        }
        #expect(chosen.sourceKind == .userLCP && chosen.sourceVersion == imported[rawIndex].fileHash && chosen.isAutomatic && chosen.bodyMismatch == nil)
        #expect(chosen.caveats.contains { $0.contains("scaled to this sensor") }, "\(chosen.caveats)")
        let candidates = confirmed.outcome.candidates
        for status in confirmed.components where status.profileAvailable {
            // Batch B1-H: plus S17b's calibrated-range label on vignetting when the resolution says so.
            let outside = status.component == .vignetting && confirmed.resolved?.flags.contains(.vignettingOutsideCalibratedRange) == true
            #expect(status.state == .notApplied(.notInRecipe)
                && status.labels == [.unqualified, .importedAdobeLCP] + (outside ? [.outsideCalibratedRange] : []),
                    "\(status.component): \(status.state) \(status.labels)")
        }
        let flags = Set(confirmed.resolved?.flags ?? [])
        #expect(confirmed.status(.distortion)?.profileAvailable == true && flags.contains(.lcpConventionUnverified)
            && flags.isSubset(of: [.lcpConventionUnverified, .vignettingOutsideCalibratedRange]),
                "\(String(describing: confirmed.status(.distortion))) \(String(describing: confirmed.resolved?.flags))")
        try S17Lens.writeEvidence([
            "files": files, "candidates": candidates.count, "automaticRAWProfile": chosen.isAutomatic,
            "outcome": confirmed.outcome.ledgerName,
            "componentsAfterConfirmation": confirmed.components.map { ["component": $0.component.rawValue, "state": $0.state.ledgerName, "labels": $0.labels.map(\.rawValue)] },
            "note": "local-only run on the user's private LCP files; counts and outcomes only, no profile values",
        ], name: "s17a-user-lcp-local.json")
    }

    /// C17-4: which image-centre convention the first real LCP suggests, as a band only
    /// ("≈0.33", "≈0.5" or "other"); the value itself is never recorded.
    static func centreBand(_ profile: LCPProfile) -> String {
        guard let centre = profile.subProfiles.compactMap(\.geometry).first?.imageYCenter else { return "absent" }
        if abs(centre - 1.0 / 3) < 0.05 { return "≈0.33" }
        if abs(centre - 0.5) < 0.05 { return "≈0.5" }
        return "other"
    }
}
