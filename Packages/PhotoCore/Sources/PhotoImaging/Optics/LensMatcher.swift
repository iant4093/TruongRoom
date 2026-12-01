import Foundation
import PhotoDomain
import PhotoParsers

/// An Adobe LCP the user imported themselves (local only; ADR-031 item 5, ADR-054 items 4, 9).
/// S17a only parses and matches such profiles; the import store and its UI are S17b, so the app
/// passes none yet.
public struct ImportedLensProfile: Sendable, Hashable {
    /// SHA-256 of the imported file (lowercase hexadecimal).
    public let fileHash: String
    public let profile: LCPProfile

    public init(fileHash: String, profile: LCPProfile) {
        self.fileHash = fileHash
        self.profile = profile
    }
}

/// Exact-identity lens matching (S17a brief section 3; document 11).
///
/// - **Camera:** EXIF make and model must equal (case-insensitive, whitespace-collapsed) exactly
///   one database camera, which gives the mount and crop factor.
/// - **Lens:** the canonical ordered word lists must be equal (``LensIdentityTokens``); the only
///   allowed difference is a leading maker name. No subset, reordering or similarity score.
///   Canon's numeric LensType and the focal length alone are never used.
/// - **Mount gate:** a lens listing the camera's mount is native; one listing a mount the
///   camera's mount declares `<compat>` is adapted; anything else is other-mount. Only a native
///   match can be automatic. An other-mount match is an alias of kind `otherMount-sameOptics`
///   (the manifest records the evidence) or `otherMount-unverifiedOptics`; it is offered and
///   used only after the user's confirmation.
/// - **Crop gate:** a calibration is usable only if image crop ÷ calibration crop ≥ 0.96.
/// - **Imported LCP:** automatic when its camera make equals the photo's, its sensor format is the
///   camera's and it is a RAW profile (ADR-142: another body model of that make and format is a stated
///   caveat, not a body difference); otherwise it is offered with the body difference stated. An automatic
///   imported profile takes precedence over Lensfun (ADR-142 item 4).
public enum LensMatcher {
    public struct Match: Sendable {
        public let outcome: LensMatchOutcome
        /// The database camera, when identified.
        public let camera: LensfunCamera?
        /// The database lens behind each Lensfun candidate, by candidate ID.
        public let lenses: [String: LensfunLens]
        /// ADR-142 item 9: imported profiles that name this lens but resolve to no usable component for this photo
        /// (no distortion, vignetting or lateral-CA model). They are never preferred and never offered.
        public var unusableImported: [String] = []
    }

    /// A user LCP counts as made for this camera's sensor when the crop factors agree this closely.
    static let sensorFormatTolerance = 0.04

    public enum CameraLookup: Sendable, Hashable {
        case found(LensfunCamera)
        case unidentified(LensUnidentifiedReason)
    }

    public static func camera(in database: LensfunDatabase, make: String?, model: String?) -> CameraLookup {
        guard let make, let model else { return .unidentified(.noCameraData) }
        let wantedMake = LensIdentityTokens.normalizedCameraText(make)
        let wantedModel = LensIdentityTokens.normalizedCameraText(model)
        guard !wantedMake.isEmpty, !wantedModel.isEmpty else { return .unidentified(.noCameraData) }
        let found = database.cameras.filter { camera in
            camera.makers.contains { LensIdentityTokens.normalizedCameraText($0.value) == wantedMake }
                && camera.models.contains { LensIdentityTokens.normalizedCameraText($0.value) == wantedModel }
        }
        guard let first = found.first else { return .unidentified(.cameraNotInDatabase) }
        // Exactly one database camera: two entries with this make and model (for example
        // aspect-ratio variants with different crop factors) are not resolved by guessing.
        guard found.count == 1 else { return .unidentified(.cameraAmbiguous) }
        return .found(first)
    }

    public static func match(
        shot: LensShotIdentity, loaded: LoadedLensDatabase, imported: [ImportedLensProfile] = [], confirmed: Set<String> = []
    ) -> Match {
        let camera: LensfunCamera
        switch self.camera(in: loaded.database, make: shot.cameraMake, model: shot.cameraModel) {
        case .unidentified(let reason):
            return Match(outcome: .unidentified(reason), camera: nil, lenses: [:])
        case .found(let found):
            camera = found
        }
        guard let lensModel = shot.lensModel?.trimmingCharacters(in: .whitespaces), !lensModel.isEmpty else {
            return Match(outcome: .unidentified(.noLensModel), camera: camera, lenses: [:])
        }

        var candidates: [LensCandidate] = []
        var lenses: [String: LensfunLens] = [:]
        let compatible = loaded.database.compatibleMounts(of: camera.mount)
        // B1 review F2: a candidate's ID suffix is its entry number among every database entry with
        // its `maker|model` (``LensProfileResolver/lensfunKey(_:entry:)``), so the Assign Lens sheet,
        // a later candidate request and the stored profile key all name the same entry.
        var entries = EntryCounter()
        for lens in loaded.database.lenses {
            let entry = entries.next(lens)
            let makers = lens.makers.map(\.value)
            guard lens.models.contains(where: { LensIdentityTokens.sameModel(lensModel, $0.value, makers: makers) }) else { continue }
            let candidate = lensfunCandidate(
                lens, camera: camera, compatible: compatible, loaded: loaded, confirmed: confirmed, suffix: LensProfileResolver.entrySuffix(entry)
            )
            lenses[candidate.id] = lens
            candidates.append(candidate)
        }
        var unusableImported: [String] = []
        for profile in imported {
            let names = [profile.profile.lensName, profile.profile.displayLensName].filter { !$0.isEmpty }
            guard names.contains(where: { LensIdentityTokens.sameModel(lensModel, $0, makers: []) }) else { continue }
            // ADR-142 item 9: a profile with no usable model for this photo (for example no FocalLengthX in any model)
            // would assign nothing; it is passed over so Lensfun, or no correction, stays in charge.
            guard importedUsable(profile, shot: shot, imageCrop: camera.cropFactor) else {
                unusableImported.append(profile.profile.displayLensName.isEmpty ? profile.profile.lensName : profile.profile.displayLensName)
                continue
            }
            candidates.append(importedCandidate(profile, shot: shot, camera: camera, confirmed: confirmed))
        }

        // Automatic candidates and the ones the user confirmed are in use; the rest are offered.
        var inUse = candidates.filter { $0.isAutomatic || ($0.confirmed && $0.cropUsable) }
        // ADR-142 item 4: an imported Adobe profile made for this camera make, sensor format and lens takes
        // precedence over Lensfun (Lensfun stays the default otherwise). Among several such profiles one is
        // chosen by ``importedPrecedence(_:_:shot:)``; user-confirmed candidates are unaffected.
        let automaticImported = inUse.filter { $0.isAutomatic && $0.sourceKind == .userLCP }
        if let preferred = automaticImported.min(by: { importedPrecedence($0, $1, shot: shot, cameraCrop: camera.cropFactor, imported: imported) }) {
            inUse = inUse.filter { !$0.isAutomatic || $0.id == preferred.id }
        }
        let outcome: LensMatchOutcome
        if inUse.count == 1, let only = inUse.first {
            outcome = only.isAutomatic ? .exact(only) : .confirmed(only)
        } else if inUse.count > 1 {
            outcome = .ambiguous(inUse)
        } else if !candidates.isEmpty {
            outcome = .candidatesNeedConfirmation(candidates)
        } else {
            outcome = .noEntry
        }
        var result = Match(outcome: outcome, camera: camera, lenses: lenses)
        result.unusableImported = unusableImported
        return result
    }

    /// ADR-142 item 9: whether an imported profile resolves to at least one component (distortion, vignetting or
    /// lateral CA) for this shot. Without the shot's focal length, each calibrated focal length is tried.
    static func importedUsable(_ imported: ImportedLensProfile, shot: LensShotIdentity, imageCrop: Double) -> Bool {
        let focals = shot.focalLength.map { [$0] } ?? imported.profile.focalLengths
        for focal in focals where focal.isFinite && focal > 0 {
            guard let resolution = try? LCPEvaluator.resolve(imported.profile, focal: focal, fNumber: shot.fNumber, imageCrop: imageCrop,
                                                             orientation: .up) else { continue }
            if resolution.distortion != nil || resolution.vignetting != nil || resolution.tca != nil { return true }
        }
        return false
    }

    /// ADR-142: whether automatic imported candidate `a` ranks before `b`: the exact camera body first, then the
    /// calibration sensor format closest to the camera's crop factor, then more sub-profiles, then the lower
    /// file hash (deterministic).
    static func importedPrecedence(
        _ a: LensCandidate, _ b: LensCandidate, shot: LensShotIdentity, cameraCrop: Double, imported: [ImportedLensProfile]
    ) -> Bool {
        func profile(_ candidate: LensCandidate) -> LCPProfile? { imported.first { $0.fileHash == candidate.sourceVersion }?.profile }
        func sameBody(_ candidate: LensCandidate) -> Bool {
            guard let model = profile(candidate)?.cameraModel else { return false }
            return LensIdentityTokens.normalizedCameraText(model) == LensIdentityTokens.normalizedCameraText(shot.cameraModel ?? "")
        }
        let bodyA = sameBody(a), bodyB = sameBody(b)
        if bodyA != bodyB { return bodyA }
        if cameraCrop > 0 {
            let distanceA = abs(a.calibrationCrop / cameraCrop - 1), distanceB = abs(b.calibrationCrop / cameraCrop - 1)
            if distanceA != distanceB { return distanceA < distanceB }
        }
        let countA = profile(a)?.subProfiles.count ?? 0, countB = profile(b)?.subProfiles.count ?? 0
        if countA != countB { return countA > countB }
        return a.sourceVersion < b.sourceVersion
    }

    /// Entry numbers in database order (``LensProfileResolver/lensfunEntry(_:in:)`` for a whole pass).
    struct EntryCounter {
        private var seen: [String: Int] = [:]

        /// The entry number of `lens`; call once per database lens, in database order.
        mutating func next(_ lens: LensfunLens) -> Int {
            let key = LensProfileResolver.lensfunKey(lens)
            let entry = (seen[key] ?? 0) + 1
            seen[key] = entry
            return entry
        }
    }

    // MARK: Candidates

    static func lensfunCandidate(
        _ lens: LensfunLens, camera: LensfunCamera, compatible: Set<String>, loaded: LoadedLensDatabase, confirmed: Set<String>,
        suffix: String
    ) -> LensCandidate {
        let relation: LensMountRelation = lens.mounts.contains(camera.mount) ? .native
            : (lens.mounts.contains(where: compatible.contains) ? .adaptedViaCompat : .otherMount)
        let maker = lens.primaryMaker
        let model = lens.primaryModel
        let id = "\(loaded.source.id)|\(maker)|\(model)|\(camera.mount)\(suffix)"
        var aliasKind: LensAliasKind?
        var evidence: String?
        var caveats: [String] = []
        if relation == .otherMount {
            let alias = loaded.manifest.aliases.first {
                $0.source == loaded.source.id && $0.lensMaker == maker && $0.lensModel == model && $0.cameraMount == camera.mount
                    && $0.kind == LensAliasKind.otherMountSameOptics.rawValue
            }
            aliasKind = alias == nil ? .otherMountUnverifiedOptics : .otherMountSameOptics
            evidence = alias?.evidence
            caveats = alias?.caveats ?? []
        }
        let cropUsable = LensfunInterpolation.cropUsable(calibrationCrop: lens.cropFactor, imageCrop: camera.cropFactor)
        if !cropUsable {
            caveats.append(String(
                format: "Calibrated on a smaller sensor (crop %.3f) than this camera's (crop %.3f): it does not cover the frame.",
                lens.cropFactor, camera.cropFactor
            ))
        }
        return LensCandidate(
            id: id, sourceKind: relation == .native ? .lensfunExact : .lensfunOtherMount, sourceID: loaded.source.id,
            sourceVersion: loaded.source.version, maker: maker, model: model, mounts: lens.mounts, mountRelation: relation,
            aliasKind: aliasKind, aliasEvidence: evidence, confirmed: confirmed.contains(id), calibrationCrop: lens.cropFactor,
            cropUsable: cropUsable, components: availability(of: lens), caveats: caveats
        )
    }

    static func availability(of lens: LensfunLens) -> LensComponentAvailability {
        let distortion = lens.distortion.filter { $0.model != .none }
        let tca = lens.tca.filter { $0.model != .none }
        let vignetting = lens.vignetting.filter { $0.model != .none }
        let focals = distortion.map(\.focal) + tca.map(\.focal) + vignetting.map(\.focal)
        let apertures = vignetting.map(\.aperture)
        return LensComponentAvailability(
            distortion: !distortion.isEmpty, chromaticAberration: !tca.isEmpty, vignetting: !vignetting.isEmpty,
            focalRange: range(focals), apertureRange: range(apertures), sampleCounts: [distortion.count, tca.count, vignetting.count]
        )
    }

    static func importedCandidate(
        _ imported: ImportedLensProfile, shot: LensShotIdentity, camera: LensfunCamera, confirmed: Set<String>
    ) -> LensCandidate {
        let profile = imported.profile
        let id = "userLCP|\(imported.fileHash.prefix(16))|\(camera.mount)"
        let sameMake = LensIdentityTokens.normalizedCameraText(profile.cameraMake) == LensIdentityTokens.normalizedCameraText(shot.cameraMake ?? "")
        let sameModel = profile.cameraModel.map {
            LensIdentityTokens.normalizedCameraText($0) == LensIdentityTokens.normalizedCameraText(shot.cameraModel ?? "")
        } ?? false
        let factor = profile.sensorFormatFactor
        let sameFormat = factor.map { abs(camera.cropFactor / $0 - 1) <= sensorFormatTolerance } ?? false
        var differences: [String] = []
        if !sameMake || !sameModel { differences.append("it was calibrated on another camera body") }
        if !sameFormat {
            if let factor {
                differences.append(String(format: "its calibration sensor has crop %.3f; this camera's is %.3f", factor, camera.cropFactor))
            } else {
                differences.append("it does not record its calibration sensor format")
            }
        }
        let photoLong = max(shot.imageWidth, shot.imageHeight)
        let photoShort = min(shot.imageWidth, shot.imageHeight)
        if let size = profile.calibrationImageSize, max(size.width, size.height) != photoLong || min(size.width, size.height) != photoShort {
            differences.append("its calibration frame is \(max(size.width, size.height)) × \(min(size.width, size.height)); this photo is \(photoLong) × \(photoShort)")
        }
        if profile.isCameraRawProfile == false { differences.append("it was made for non-RAW files") }
        // A different frame size alone is not a body difference: the model is normalized.
        // ADR-142 item 4 (NOTES D1): another body of the same make and sensor format is not a body difference
        // either. Adobe calibrates a lens on one body and Lightroom applies that profile to the make's other
        // bodies of that format; the difference is stated as a caveat instead.
        // ADR-142 item 10 (A6): nor is another sensor format when the profile records it (SensorFormatFactor): the
        // model is scaled to this sensor (``LensOpticalMap`` cross-sensor factor), as Lightroom applies a full-frame
        // profile to a crop body (measured: RF 100-400 at 100 mm f/5.6 matches Lightroom; lab e-lens-adobe A3 H0 FIT,
        // H5 REJECTED). A profile without its sensor format stays offered only; coverage (``cropUsable``) still applies.
        let bodyDiffers = !sameMake || factor == nil || profile.isCameraRawProfile == false
        var caveats = ["The image-centre convention and the choice between sub-profiles are unverified for imported profiles."]
        if !bodyDiffers, !sameFormat, let factor {
            caveats.append(String(format: "Calibrated on %@ (sensor crop %.3f; this camera's is %.3f); scaled to this sensor.",
                                  profile.cameraModel ?? "another body", factor, camera.cropFactor))
        } else if !bodyDiffers, !sameModel {
            caveats.append("Calibrated on \(profile.cameraModel ?? "another body") (same make and sensor format as this camera).")
        }
        return LensCandidate(
            id: id, sourceKind: .userLCP, sourceID: "userLCP", sourceVersion: imported.fileHash, maker: "",
            model: profile.displayLensName, mounts: [], mountRelation: .native, aliasKind: nil, aliasEvidence: nil,
            confirmed: confirmed.contains(id), calibrationCrop: factor ?? 0,
            cropUsable: factor.map { LensfunInterpolation.cropUsable(calibrationCrop: $0, imageCrop: camera.cropFactor) } ?? false,
            components: LensComponentAvailability(
                distortion: profile.hasDistortion, chromaticAberration: profile.hasChromaticAberration, vignetting: profile.hasVignetting,
                focalRange: range(profile.focalLengths), apertureRange: range(profile.fNumbers),
                sampleCounts: [
                    profile.subProfiles.filter(\.usableForDistortion).count, profile.subProfiles.filter(\.usableForChromaticAberration).count,
                    profile.subProfiles.filter(\.usableForVignetting).count,
                ]
            ),
            caveats: caveats,
            bodyMismatch: bodyDiffers ? differences.joined(separator: "; ") : nil
        )
    }

    private static func range(_ values: [Double]) -> ClosedRange<Double>? {
        guard let low = values.min(), let high = values.max() else { return nil }
        return low...high
    }
}
