import Foundation
import PhotoContracts
import PhotoDomain
import PhotoParsers

/// Builds the per-component lens-correction status of one photo (S17 brief section 7): who
/// corrects distortion, vignetting and lateral chromatic aberration, and under which label.
///
/// **Never a double correction.** The provider's own correction decides first:
///
/// | Provider state | TruongRoom's profile component |
/// |---|---|
/// | lens correction not supported (the six kit lenses on the R7), or supported and off | allowed |
/// | supported and on (ADR-101.4: built-in correction covers distortion and lateral CA) | distortion and CA never: "applied by decoder"; vignetting allowed |
/// | a rendered file (the camera may have corrected it) | never: "unknown" |
/// | not inspected yet | not applied (awaiting inspection) |
/// | not rendered at all (offline, missing, changed, undecodable) | not applied (not rendered) |
///
/// The render compiler enforces the same table (``LensCorrectionGuard``): a recipe that would
/// correct a decoder-applied or unknown component is refused with `unsupportedOperation`.
///
/// **S17b: the recipe decides what is applied.** A photo whose recipe holds a profile assignment
/// reports that profile (whatever the matcher would pick today: recipes are pinned): a component is
/// "applied by TruongRoom" exactly when the recipe renders it (enabled, resolved, amount above 0),
/// otherwise "not applied" with the reason (disabled, amount 0, not in the profile, not resolved).
/// A photo without an assignment reports the matcher's profile as "not applied (not in this photo's
/// edit)": Apply Lens Defaults adds it (photos imported before lens support keep their look,
/// ADR-054 item 4). A profile component is "unqualified" unless the manifest holds a "qualified"
/// row with its Q02 evidence; it holds none (ADR-054 item 5).
public enum LensCorrectionStatusBuilder {
    public static func report(
        request: LensStatusRequest, loaded: LoadedLensDatabase?, databaseStatus: LensDatabaseStatus, imported: [ImportedLensProfile] = []
    ) -> LensCorrectionReport {
        let recipe = request.recipeLens
        guard let loaded else {
            // Without the database the recipe still renders its own pinned terms.
            let components = LensComponent.displayOrder.map { component in
                if let decoder = decoderState(request, component) {
                    return LensComponentStatus(component: component, state: decoder, profileAvailable: false, labels: [])
                }
                if recipe.profile != nil { return recipeStatus(component, recipe: recipe, manifest: nil, sourceID: nil, body: "", focal: nil) }
                return LensComponentStatus(component: component, state: .notApplied(.databaseUnavailable), profileAvailable: false, labels: [])
            }
            return LensCorrectionReport(
                shot: request.shot, database: databaseStatus, cameraMount: nil, cameraCrop: nil, outcome: .noEntry, components: components,
                resolved: recipe.resolved.map { display($0, shot: recipe.shot) }, hasQualificationEvidence: false
            )
        }
        let match = LensMatcher.match(shot: request.shot, loaded: loaded, imported: imported, confirmed: request.confirmedCandidateIDs)
        let selected = match.outcome.selected
        let notes = match.unusableImported.isEmpty ? [] : [unusableImportedNote(fallback: selected)]
        let lens = selected.flatMap { match.lenses[$0.id] }
        let cameraModel = request.shot.cameraModel ?? ""
        var anyEvidence = false

        if recipe.profile != nil {
            let sourceID = recipe.profile?.source == .lensfun && recipe.profile?.sourceVersion == loaded.source.version ? loaded.source.id : nil
            let components = LensComponent.displayOrder.map { component -> LensComponentStatus in
                if let decoder = decoderState(request, component) {
                    return LensComponentStatus(component: component, state: decoder, profileAvailable: recipe.resolved?.has(component) ?? false, labels: [])
                }
                let status = recipeStatus(component, recipe: recipe, manifest: loaded.manifest, sourceID: sourceID, body: cameraModel,
                                          focal: recipe.shot.focalMM)
                if status.labels.contains(.qualified) { anyEvidence = true }
                return status
            }
            return LensCorrectionReport(
                shot: request.shot, database: databaseStatus, cameraMount: match.camera?.mount, cameraCrop: match.camera?.cropFactor,
                outcome: match.outcome, components: components, resolved: recipe.resolved.map { display($0, shot: recipe.shot) },
                hasQualificationEvidence: anyEvidence, notes: notes
            )
        }

        var resolved: LensResolvedTerms?
        if let selected, let camera = match.camera {
            resolved = resolve(candidate: selected, lens: lens, shot: request.shot, imageCrop: camera.cropFactor, orientation: request.orientation,
                               imported: imported)
        }
        let components = LensComponent.displayOrder.map { component -> LensComponentStatus in
            let available = selected?.components.has(component) ?? false
            if let decoder = decoderState(request, component) {
                return LensComponentStatus(component: component, state: decoder, profileAvailable: available, labels: [])
            }
            guard let selected else {
                return LensComponentStatus(
                    component: component, state: .notApplied(reasonWithoutSelection(match.outcome)), profileAvailable: false, labels: []
                )
            }
            guard available else {
                return LensComponentStatus(component: component, state: .notApplied(.componentNotInProfile), profileAvailable: false, labels: [])
            }
            let state: LensComponentState
            if let lens, CorrectionStatusRules.usesUnsupportedModel(lens, component) {
                state = .notApplied(.unsupportedModel)
            } else {
                state = .notApplied(.notInRecipe)
            }
            var labels: [LensQualificationLabel] = []
            let qualified = isQualified(
                loaded.manifest, source: selected.sourceID, maker: selected.maker, model: selected.model, component: component, body: cameraModel,
                focal: request.shot.focalLength
            )
            if qualified { anyEvidence = true }
            labels.append(qualified ? .qualified : .unqualified)
            let dispute = findDispute(loaded.manifest, source: selected.sourceID, maker: selected.maker, model: selected.model, component: component)
            if dispute != nil { labels.append(.disputed) }
            if selected.sourceKind == .userLCP { labels.append(.importedAdobeLCP) }
            if selected.mountRelation == .otherMount { labels.append(.otherMount) }
            if selected.confirmed, !selected.isAutomatic { labels.append(.userAssigned) }
            if let resolved, resolved.flags.contains(outsideFlag(component)) { labels.append(.outsideCalibratedRange) }
            return LensComponentStatus(component: component, state: state, profileAvailable: true, labels: labels, dispute: dispute?.summary)
        }
        return LensCorrectionReport(
            shot: request.shot, database: databaseStatus, cameraMount: match.camera?.mount, cameraCrop: match.camera?.cropFactor,
            outcome: match.outcome, components: components, resolved: resolved, hasQualificationEvidence: anyEvidence, notes: notes
        )
    }

    /// ADR-142 item 9: the panel's note when an imported Adobe profile was passed over.
    static func unusableImportedNote(fallback: LensCandidate?) -> String {
        switch fallback?.sourceKind {
        case .lensfunExact?, .lensfunOtherMount?: "Adobe profile has no usable model for this lens; using Lensfun"
        case .some: "Adobe profile has no usable model for this lens"
        case nil: "Adobe profile has no usable model for this lens; no correction"
        }
    }

    /// One component of a photo whose recipe holds a profile assignment.
    static func recipeStatus(
        _ component: LensComponent, recipe: LensProfileValues, manifest: LensProfileManifest?, sourceID: String?, body: String, focal: Double?
    ) -> LensComponentStatus {
        let available = recipe.resolved?.has(component) ?? false
        let state: LensComponentState
        if recipe.renders(component) {
            state = .appliedByTruongRoom
        } else if !recipe.enabled {
            state = .notApplied(.disabledInRecipe)
        } else if recipe.resolved == nil {
            state = .notApplied(.notResolved)
        } else if !available {
            state = .notApplied(.componentNotInProfile)
        } else {
            state = .notApplied(.amountZero)
        }
        guard let profile = recipe.profile, available || recipe.resolved == nil else {
            return LensComponentStatus(component: component, state: state, profileAvailable: available, labels: [])
        }
        let names = makerAndModel(profile)
        var labels: [LensQualificationLabel] = []
        var disputeText: String?
        if let manifest, let sourceID,
           isQualified(manifest, source: sourceID, maker: names.maker, model: names.model, component: component, body: body, focal: focal) {
            labels.append(.qualified)
        } else {
            labels.append(.unqualified)
        }
        if let manifest, let sourceID, let found = findDispute(manifest, source: sourceID, maker: names.maker, model: names.model, component: component) {
            labels.append(.disputed)
            disputeText = found.summary
        }
        if profile.source == .userLCP { labels.append(.importedAdobeLCP) }
        if profile.mountRelation == .otherMount { labels.append(.otherMount) }
        if recipe.selection.mode != .auto { labels.append(.userAssigned) }
        if let resolved = recipe.resolved, resolved.flags.contains(outsideFlag(component)) { labels.append(.outsideCalibratedRange) }
        return LensComponentStatus(component: component, state: state, profileAvailable: available, labels: labels, dispute: disputeText)
    }

    /// `maker|model` of a Lensfun key (the model may itself contain "|"; the `#n` of a later
    /// database entry with the same names, B1 review F2, is not part of the model).
    static func makerAndModel(_ profile: LensProfileReference) -> (maker: String, model: String) {
        let key = profile.source == .userLCP ? profile.key : LensProfileResolver.splitLensfunKey(profile.key).key
        guard profile.source != .userLCP, let bar = key.firstIndex(of: "|") else { return ("", profile.name) }
        return (String(key[..<bar]), String(key[key.index(after: bar)...]))
    }

    /// The recipe's resolution in the details' display form.
    static func display(_ resolution: LensProfileResolution, shot: LensShotParameters) -> LensResolvedTerms {
        func acm(_ model: LensACMModel) -> [Double] { [model.focalX, model.focalY, model.centerX, model.centerY] + model.terms }
        var distortion: LensResolvedDistortion?
        switch resolution.distortion {
        case .poly3(let k1)?: distortion = LensResolvedDistortion(model: "poly3", terms: [k1], realFocal: resolution.realFocal)
        case .poly5(let k1, let k2)?: distortion = LensResolvedDistortion(model: "poly5", terms: [k1, k2], realFocal: resolution.realFocal)
        case .ptlens(let a, let b, let c)?: distortion = LensResolvedDistortion(model: "ptlens", terms: [a, b, c], realFocal: resolution.realFocal)
        case .acm(let model)?: distortion = LensResolvedDistortion(model: "acm", terms: acm(model), realFocal: resolution.realFocal)
        case nil: break
        }
        var tca: LensResolvedTCA?
        switch resolution.tca {
        case .linear(let red, let blue)?: tca = LensResolvedTCA(model: "linear", terms: [red, blue])
        case .poly3(let terms)?: tca = LensResolvedTCA(model: "poly3", terms: terms)
        case .acm(let red, let blue)?: tca = LensResolvedTCA(model: "acm", terms: acm(red.model) + [red.scale] + acm(blue.model) + [blue.scale])
        case nil: break
        }
        var vignetting: LensResolvedVignetting?
        switch resolution.vignetting {
        case .pa(let k1, let k2, let k3)?: vignetting = LensResolvedVignetting(model: "pa", terms: [k1, k2, k3])
        case .acm(let model)?: vignetting = LensResolvedVignetting(model: "acm", terms: acm(model))
        case nil: break
        }
        return LensResolvedTerms(
            focalLength: shot.focalMM, fNumber: shot.fNumber, imageCrop: resolution.imageCrop, distortion: distortion, chromaticAberration: tca,
            vignetting: vignetting, flags: resolution.flags
        )
    }

    static func findDispute(
        _ manifest: LensProfileManifest, source: String, maker: String, model: String, component: LensComponent
    ) -> LensProfileManifest.Dispute? {
        manifest.disputes.first {
            $0.source == source && $0.lensMaker == maker && $0.lensModel == model && $0.component == component.rawValue
        }
    }

    // MARK: Decoder gate

    /// The state the decoder forces on `component`, or nil when TruongRoom's own profile component is
    /// allowed. ADR-101.4: built-in lens correction (``LensStatusRequest/decoder`` is the state the photo
    /// decodes with, its recipe's recorded value included) covers distortion and lateral CA only.
    static func decoderState(_ request: LensStatusRequest, _ component: LensComponent) -> LensComponentState? {
        guard request.sourceRenderable else { return .notApplied(.sourceNotRendered) }
        guard request.providerKind == .raw else { return .unknown }
        guard let decoder = request.decoder else { return .notApplied(.awaitingInspection) }
        return LensCorrectionGuard.profileAllowed(component, decoder: decoder) ? nil : .appliedByDecoder
    }

    static func reasonWithoutSelection(_ outcome: LensMatchOutcome) -> LensNotAppliedReason {
        switch outcome {
        case .unidentified: .lensUnidentified
        case .noEntry: .noProfile
        case .ambiguous: .ambiguous
        case .candidatesNeedConfirmation(let candidates):
            candidates.contains(where: \.cropUsable) ? .needsConfirmation : .calibrationDoesNotCoverSensor
        case .exact, .confirmed: .notInRecipe
        }
    }

    // MARK: Qualification

    static func isQualified(
        _ manifest: LensProfileManifest, source: String, maker: String, model: String, component: LensComponent, body: String, focal: Double?
    ) -> Bool {
        manifest.qualification.contains { row in
            row.status == LensQualificationLabel.qualified.rawValue && !row.evidenceRow.isEmpty && row.source == source
                && row.lensMaker == maker && row.lensModel == model && row.component == component.rawValue
                && LensIdentityTokens.normalizedCameraText(row.body) == LensIdentityTokens.normalizedCameraText(body)
                && (focal.map { row.focalRange.contains($0) } ?? false)
        }
    }

    static func outsideFlag(_ component: LensComponent) -> LensResolutionFlag {
        switch component {
        case .distortion: .distortionOutsideCalibratedRange
        case .vignetting: .vignettingOutsideCalibratedRange
        case .chromaticAberration: .chromaticAberrationOutsideCalibratedRange
        }
    }

    // MARK: Resolved terms

    /// The selected profile's terms at the shot's focal length and aperture, for display (what Apply
    /// Lens Defaults would store).
    static func resolve(
        candidate: LensCandidate, lens: LensfunLens?, shot: LensShotIdentity, imageCrop: Double, orientation: ExifOrientation,
        imported: [ImportedLensProfile]
    ) -> LensResolvedTerms {
        let assignment: LensAssignment?
        if let lens {
            assignment = LensProfileResolver.lensfunAssignment(
                lens: lens, mountRelation: candidate.mountRelation, sourceVersion: candidate.sourceVersion, imageCrop: imageCrop,
                orientation: orientation, shot: .exif(shot), selection: .auto
            )
        } else if let profile = imported.first(where: { $0.fileHash == candidate.sourceVersion }) {
            assignment = LensProfileResolver.lcpAssignment(
                profile, mountRelation: candidate.mountRelation, imageCrop: imageCrop, orientation: orientation, shot: .exif(shot), selection: .auto
            )
        } else {
            assignment = nil
        }
        guard let assignment, let resolved = assignment.resolved else {
            let flags: [LensResolutionFlag] = shot.focalLength == nil ? [.noFocalLength] : (lens == nil ? [.lcpConventionUnverified] : [])
            return LensResolvedTerms(
                focalLength: shot.focalLength, fNumber: shot.fNumber, imageCrop: imageCrop, distortion: nil, chromaticAberration: nil, vignetting: nil,
                flags: flags
            )
        }
        return display(resolved, shot: assignment.shot)
    }
}
