import Foundation
import PhotoDomain

/// The words of the Lens Corrections panel (S17 brief section 7). Pure functions of a
/// ``LensCorrectionReport`` so the unit tests, the panel and the real-use checks read the same
/// text. Every line says what is true in this build: a component is applied by TruongRoom only when
/// the photo's own edit applies it, a profile is "unqualified" without Q02 evidence (ADR-054 item 5:
/// no controlled captures), an other-mount profile needs the user's confirmation or assignment, and
/// a missing profile is stated, never substituted by a near name.
public enum LensStatusText {
    /// S17b: the panel's footnote (S17a's "status only" note is gone: corrections are applied).
    public static let statusOnlyNote = "Lens corrections are unqualified until controlled captures are measured (no Q02 evidence)."
    /// S17b: a photo whose recipe has no lens correction while a profile matches.
    public static let defaultsNote = "This photo has no lens correction in its edit. Apply Lens Defaults adds the matched profile."
    public static let reading = "Reading lens data…"
    public static let noPhoto = "Open a photo to see its lens corrections"

    // MARK: Built-in lens correction (ADR-101)

    /// The Lens panel's "Built-in" row: the file's own lens correction (camera data) as the photo
    /// decodes it. There is no switch: Lightroom has none where it forces built-in correction, and
    /// TruongRoom follows its policy (ADR-101.3). nil for a rendered file, and for a photo edited before
    /// ADR-101 whose decoder has no such correction (nothing to say).
    ///
    /// - `recorded`: the recipe's ``RecipeProviderConfig/builtInLensCorrection`` (nil: an earlier process);
    /// - `decoder`: the provider's read-back state (nil: not inspected yet).
    public static func builtInLine(recorded: BuiltInLensCorrection?, decoder: LensCorrectionState?, sourceIsRaw: Bool) -> String? {
        guard sourceIsRaw else { return nil }
        let unverified = recorded.map { $0.verified ? "" : " · unverified" } ?? ""
        guard let recorded else {
            // Recorded nothing: the photo keeps its earlier process (the decoder's default), ADR-100.1.
            guard let decoder, decoder.supported else { return nil }
            return decoder.enabled
                ? "Built-in lens correction (camera data) — applied by the decoder's default (earlier process)"
                : "Built-in lens correction (camera data) — off by the decoder's default (earlier process)"
        }
        guard let decoder else { return "Built-in lens correction (camera data) — \(recorded.enabled ? "on" : "off") (inspecting…)\(unverified)" }
        if recorded.enabled {
            return decoder.supported
                ? "Built-in lens correction (camera data) — applied, as Lightroom\(unverified)"
                : "Built-in lens correction (camera data) — Apple's decoder cannot apply it to this file\(unverified)"
        }
        return decoder.supported
            ? "Built-in lens correction (camera data) — off, as Lightroom\(unverified)"
            : "Built-in lens correction: none for this file"
    }

    /// Machine-readable value of the row: `recorded=on rule=fujifilmGeometry policy=1 verified=yes supported=yes applied=yes`
    /// (`recorded=none` for an earlier process; `supported=unknown` before inspection).
    public static func builtInValue(recorded: BuiltInLensCorrection?, decoder: LensCorrectionState?) -> String {
        let supported = decoder.map { $0.supported ? "yes" : "no" } ?? "unknown"
        let effective = decoder.map { $0.effective(recorded: recorded?.enabled).corrects ? "yes" : "no" } ?? "unknown"
        guard let recorded else { return "recorded=none supported=\(supported) applied=\(effective)" }
        return "recorded=\(recorded.valueToken) rule=\(recorded.rule) policy=\(recorded.policy) verified=\(recorded.verified ? "yes" : "no") supported=\(supported) applied=\(effective)"
    }

    // MARK: Lens line

    public static func lensLine(_ report: LensCorrectionReport) -> String {
        if case .unavailable(let code, _) = report.database { return "Lens database unavailable: \(databaseProblem(code))" }
        if case .loading = report.database { return reading }
        let name = report.shot.lensModel?.trimmingCharacters(in: .whitespaces) ?? ""
        switch report.outcome {
        case .unidentified(.noLensModel):
            return "None in the file (manual lens?)"
        case .unidentified(.noCameraData):
            return "\(name.isEmpty ? "Unknown lens" : name) · the file records no camera"
        case .unidentified(.cameraNotInDatabase):
            return "\(name.isEmpty ? "Unknown lens" : name) · camera \(report.shot.cameraModel ?? "") is not in the lens database"
        case .unidentified(.cameraAmbiguous):
            return "\(name.isEmpty ? "Unknown lens" : name) · camera \(report.shot.cameraModel ?? "") matches several database entries"
        case .exact(let candidate):
            return "\(candidate.model) · exact match · \(relation(candidate, cameraMount: report.cameraMount))"
        case .confirmed(let candidate):
            return "\(candidate.model) · \(relation(candidate, cameraMount: report.cameraMount)) · confirmed by you"
        case .ambiguous(let candidates):
            return "\(name) · \(candidates.count) profiles match · choose one with Assign Lens…"
        case .candidatesNeedConfirmation(let candidates):
            let usable = candidates.filter(\.cropUsable)
            if usable.isEmpty { return "\(name) · the only profile's calibration does not cover this sensor" }
            return usable.count == 1
                ? "\(name) · 1 profile needs your confirmation"
                : "\(name) · \(usable.count) profiles need your confirmation"
        case .noEntry:
            return "No profile for this lens: Import LCP… / Assign Lens…"
        }
    }

    /// "Canon RF", "adapted (EF profile on Canon RF)", "other mount (Sony E, Fujifilm X) · same optics",
    /// "imported profile, calibrated on another body".
    public static func relation(_ candidate: LensCandidate, cameraMount: String?) -> String {
        if candidate.sourceKind == .userLCP {
            return candidate.bodyMismatch == nil ? "imported profile for this camera" : "imported profile, calibrated differently"
        }
        let mounts = candidate.mounts.prefix(5).joined(separator: ", ") + (candidate.mounts.count > 5 ? ", …" : "")
        switch candidate.mountRelation {
        case .native:
            return cameraMount ?? mounts
        case .adaptedViaCompat:
            return "adapted (\(mounts))"
        case .otherMount:
            let optics = candidate.aliasKind == .otherMountSameOptics ? "same optics" : "optics unverified"
            return "other mount (\(mounts)) · \(optics)"
        }
    }

    // MARK: Profile line

    public static func profileLine(_ report: LensCorrectionReport) -> String? {
        guard let candidate = report.outcome.selected else { return nil }
        return sourceText(candidate)
    }

    /// ADR-142 item 9: the report's notes as one line (nil when none), e.g. "Adobe profile has no usable model for this
    /// lens; using Lensfun".
    public static func notesLine(_ report: LensCorrectionReport) -> String? {
        report.notes.isEmpty ? nil : report.notes.joined(separator: " · ")
    }

    /// ADR-142 item 2: the source label of every imported (Adobe LCP) profile.
    public static let adobeImportedLabel = "Adobe (imported by you)"

    public static func sourceText(_ candidate: LensCandidate) -> String {
        switch candidate.sourceKind {
        case .lensfunExact, .lensfunOtherMount:
            return "Lensfun \(candidate.sourceVersion.prefix(8)) (bundled, CC BY-SA 3.0) · calibration crop \(number(candidate.calibrationCrop))"
        case .userLCP:
            return "\(adobeImportedLabel) · \(candidate.sourceVersion.prefix(8)) · used on this Mac only"
        case .selfCal:
            return "Self-calibration from the camera's own JPEG"
        case .manual:
            return "Manual"
        }
    }

    // MARK: Candidates awaiting confirmation

    /// One line per offered candidate (the confirm button follows it).
    public static func candidateLine(_ candidate: LensCandidate, cameraMount: String?) -> String {
        var parts = [candidate.model, relation(candidate, cameraMount: cameraMount)]
        if !candidate.cropUsable { parts.append("does not cover this sensor") }
        return parts.joined(separator: " · ")
    }

    public static func confirmationTitle(_ candidate: LensCandidate) -> String {
        candidate.sourceKind == .userLCP ? "Use this imported profile for this lens?" : "Use this other-mount profile for this lens?"
    }

    public static func confirmationMessage(_ candidate: LensCandidate, cameraMount: String?) -> String {
        var lines: [String] = []
        if candidate.sourceKind == .userLCP {
            lines.append("\(candidate.model) is an Adobe lens profile you imported.")
            if let mismatch = candidate.bodyMismatch { lines.append("It does not match this camera exactly: \(mismatch).") }
        } else {
            let mounts = candidate.mounts.joined(separator: ", ")
            lines.append("The lens database has \(candidate.model) only for other mounts (\(mounts)), not for \(cameraMount ?? "this camera's mount").")
            if let evidence = candidate.aliasEvidence {
                lines.append(evidence)
            } else {
                lines.append("There is no evidence that the version for this camera's mount has the same optics.")
            }
        }
        lines.append(contentsOf: candidate.caveats)
        lines.append("Your choice is remembered for this lens on this Mac. The profile stays labeled unqualified; Apply Lens Defaults then uses it.")
        return lines.joined(separator: "\n\n")
    }

    public static let confirmButton = "Use This Profile"
    public static let revokeButton = "Stop Using This Profile"

    // MARK: Component rows

    public static func stateText(_ state: LensComponentState) -> String {
        switch state {
        case .appliedByDecoder: "applied by the RAW decoder"
        case .appliedByTruongRoom: "applied by TruongRoom"
        case .unknown: "unknown, never corrected twice"
        case .notApplied(let reason): "not applied: \(reasonText(reason))"
        }
    }

    public static func reasonText(_ reason: LensNotAppliedReason) -> String {
        switch reason {
        case .applicationNotBuilt: "profile ready"
        case .disabledInRecipe: "Enable Profile Corrections is off"
        case .amountZero: "amount is 0"
        case .notInRecipe: "not in this photo's edit (Apply Lens Defaults)"
        case .notResolved: "the profile could not be resolved for this shot"
        case .autoCAEstimating: "estimating this photo's chromatic aberration…"
        case .autoCASkipped: "automatic estimate skipped: too few strong edges"
        case .autoCARejected: "automatic estimate rejected: it does not fit the photo"
        case .componentNotInProfile: "no data in the profile"
        case .noProfile: "no profile for this lens"
        case .needsConfirmation: "the profile needs your confirmation"
        case .ambiguous: "several profiles match"
        case .lensUnidentified: "lens not identified"
        case .databaseUnavailable: "lens database unavailable"
        case .calibrationDoesNotCoverSensor: "the calibration does not cover this sensor"
        case .unsupportedModel: "the profile uses a model this build cannot evaluate"
        case .awaitingInspection: "inspecting the RAW…"
        case .sourceNotRendered: "this photo is not rendered"
        }
    }

    /// "not applied: profile ready · unqualified · disputed". The panel's note says why nothing is
    /// applied in this build; the row stays short enough for the 300-point right column.
    public static func componentLine(_ status: LensComponentStatus) -> String {
        var parts = [stateText(status.state)] + status.labels.map(\.displayName)
        // S17c: "applied by TruongRoom · estimated · unqualified · profile CA available, not used".
        if status.component == .chromaticAberration, status.labels.contains(.estimated), status.profileAvailable {
            parts.append("profile CA available, not used")
        }
        return parts.joined(separator: " · ")
    }

    /// S17c: the Remove Chromatic Aberration checkbox's help text.
    public static let removeCAHelp = "Removes lateral chromatic aberration with an estimate made from this photo's own edges (unqualified until measured; never together with the profile's CA correction)."

    /// S17c: the estimate's details line ("Automatic CA: estimated · red c1 −1.8e-04 c3 −4e-05 · blue …").
    public static func autoCADetails(_ state: AutoCARowState) -> String {
        switch state {
        case .off: return "Automatic CA: off"
        case .estimating: return "Automatic CA: estimating (made on this Mac from the photo itself)"
        case .resolved(let resolution):
            guard resolution.status == .estimated else { return "Automatic CA: \(resolution.status.displayText)" }
            let radial = "Automatic CA: estimated · red c1 \(coefficient(resolution.c1R)) c3 \(coefficient(resolution.c3R)) · blue c1 \(coefficient(resolution.c1B)) c3 \(coefficient(resolution.c3B))"
            // ADR-131 (v2): a non-zero channel translation is shown in source pixels (v1 results have none).
            guard resolution.hasTranslation else { return radial + " (unqualified)" }
            func pixels(_ x: Double, _ y: Double) -> String { String(format: "(%+.2f, %+.2f) px", x, y) }
            return radial + " · shift red \(pixels(resolution.txR, resolution.tyR)) blue \(pixels(resolution.txB, resolution.tyB)) (unqualified)"
        }
    }

    /// Machine-readable row value for accessibility and the real-use checks:
    /// `state=notApplied:applicationNotBuilt labels=unqualified,disputed profile=yes`.
    public static func componentValue(_ status: LensComponentStatus) -> String {
        "state=\(status.state.ledgerName) labels=\(status.labels.isEmpty ? "none" : status.labels.map(\.rawValue).joined(separator: ",")) profile=\(status.profileAvailable ? "yes" : "no")"
    }

    /// S17b: the "Profile" line of a photo whose edit holds an assignment:
    /// "Lensfun bbd4332a (bundled) · Auto", "Adobe (imported by you) · 1a2b3c4d · used on this Mac only · Rule".
    public static func assignedProfileLine(_ values: LensProfileValues) -> String? {
        guard let profile = values.profile else { return nil }
        let source: String = switch profile.source {
        case .lensfun: "Lensfun \(profile.sourceVersion.prefix(8)) (bundled, CC BY-SA 3.0)"
        case .userLCP: "\(adobeImportedLabel) · \(profile.sourceVersion.prefix(8)) · used on this Mac only"
        case .projectCalibration: "TruongRoom calibration \(profile.sourceVersion.prefix(8))"
        }
        return "\(profile.name) · \(source) · \(values.selection.mode.displayName)"
    }

    /// "Viltrox 75mm F1.2 · user-assigned · other mount · imported LCP · unqualified" (S17 brief section 9 item 7).
    public static func assignmentLabels(_ values: LensProfileValues) -> String {
        guard let profile = values.profile else { return "" }
        var parts = [profile.name]
        if values.selection.mode != .auto { parts.append("user-assigned") }
        if profile.mountRelation == .otherMount { parts.append("other mount") }
        if profile.source == .userLCP { parts.append("imported LCP") }
        parts.append("unqualified")
        return parts.joined(separator: " · ")
    }

    /// "Aperture f/1.2 (entered)", "Aperture f/5.6 (from the file)", "Aperture: none".
    public static func apertureLine(_ shot: LensShotParameters) -> String {
        guard let fNumber = shot.fNumber else { return "Aperture: none" }
        let source = switch shot.apertureSource {
        case .exif: "from the file"
        case .manual: "entered"
        case .rule: "from the rule"
        case .none: "none"
        }
        return "Aperture f/\(number(fNumber)) (\(source))"
    }

    /// The coverage line part (S04 `develop.coverage`): "Lens: distortion+vignetting TruongRoom
    /// (Lensfun, unqualified)", "Lens: none", "Lens: decoder".
    public static func coverageText(_ report: LensCorrectionReport, profile: LensProfileValues) -> String {
        // S17c: the automatic CA estimate is named apart from the profile ("… · CA auto").
        let autoCA = report.components.contains { $0.component == .chromaticAberration && $0.state == .appliedByTruongRoom && $0.labels.contains(.estimated) }
        let suffix = autoCA ? " · CA auto" : ""
        let applied = report.components.filter { $0.state == .appliedByTruongRoom && !($0.component == .chromaticAberration && autoCA) }.map(\.component)
        if report.components.contains(where: { $0.state == .appliedByDecoder }) { return "Lens: applied by the RAW decoder" + suffix }
        guard !applied.isEmpty else { return autoCA ? "Lens: CA auto" : "Lens: none" }
        let names = applied.map { component -> String in
            switch component {
            case .distortion: "distortion"
            case .vignetting: "vignetting"
            case .chromaticAberration: "CA"
            }
        }.joined(separator: "+")
        let source = profile.profile?.source == .userLCP ? "imported LCP" : "Lensfun"
        return "Lens: \(names) TruongRoom (\(source), unqualified)" + suffix
    }

    /// The lens part of the S04 coverage line (`develop.coverage`) when TruongRoom applies a
    /// correction to the photo (a profile component or the automatic CA estimate): ``coverageText``.
    /// nil otherwise, and then the line keeps the decoder's own statement ("Lens corrections: none
    /// applied (unknown)" or "applied by the Apple decoder"), which says nothing about our profile.
    /// Batch B2-A lease 9 saw "none applied (unknown)" beside an enabled RF 100-400 profile: the
    /// line now names what the photo's edit applies.
    public static func coverageLinePart(_ report: LensCorrectionReport, profile: LensProfileValues) -> String? {
        guard report.components.contains(where: { $0.state == .appliedByTruongRoom }) else { return nil }
        return coverageText(report, profile: profile)
    }

    /// Machine-readable lens value: `outcome=exact source=lensfunExact mount=native candidates=1 database=available`.
    public static func lensValue(_ report: LensCorrectionReport) -> String {
        let selected = report.outcome.selected
        let database: String
        switch report.database {
        case .loading: database = "loading"
        case .available: database = "available"
        case .unavailable(let code, _): database = "unavailable:\(code.rawValue)"
        }
        return [
            "outcome=\(report.outcome.ledgerName)", "source=\(selected?.sourceKind.rawValue ?? "none")",
            "mount=\(selected?.mountRelation.rawValue ?? "none")", "alias=\(selected?.aliasKind?.rawValue ?? "none")",
            "candidates=\(report.outcome.candidates.count)", "database=\(database)",
        ].joined(separator: " ")
    }

    // MARK: Details

    /// The lines of the details popover: match path, source and licence, resolved terms,
    /// calibrated range, flags, disputes and the qualification evidence (or its absence).
    public static func details(_ report: LensCorrectionReport, unqualifiedLabel: String = "unqualified (no controlled captures)") -> [String] {
        var lines: [String] = []
        switch report.database {
        case .loading:
            lines.append("Lens database: loading")
        case .available(let sourceID, let version, let license, let fileCount, let lensCount, let cameraCount):
            lines.append("Lens database: \(sourceID) (Lensfun commit \(version.prefix(12))), \(license); \(fileCount) files verified by SHA-256; \(lensCount) lenses, \(cameraCount) cameras")
            lines.append("Lensfun database © the Lensfun contributors, CC BY-SA 3.0, included unmodified. No Lensfun program code is used.")
        case .unavailable(let code, let reason):
            lines.append("Lens database unavailable (\(code.rawValue)): \(reason)")
        }
        let shot = report.shot
        lines.append("Photo: camera \(shot.cameraMake ?? "(none)") / \(shot.cameraModel ?? "(none)"); lens name in file: \(shot.lensModel ?? "(none)")")
        lines.append("Shot: focal length \(shot.focalLength.map { number($0) + " mm" } ?? "(none)"); aperture \(shot.fNumber.map { "f/" + number($0) } ?? "(none)"); \(shot.imageWidth) × \(shot.imageHeight)")
        if let mount = report.cameraMount, let crop = report.cameraCrop {
            lines.append("Camera in database: mount \(mount), crop factor \(number(crop))")
        }
        lines.append("Match: \(matchPath(report.outcome)). Identity uses canonical words in order plus the mount gate; the numeric LensType is never used.")
        for candidate in report.outcome.candidates {
            let range = candidate.components.focalRange.map { "focal \(number($0.lowerBound))–\(number($0.upperBound)) mm" } ?? "no focal range"
            let apertures = candidate.components.apertureRange.map { ", f/\(number($0.lowerBound))–\(number($0.upperBound))" } ?? ""
            lines.append("Profile: \(candidate.model) — \(sourceText(candidate)); mounts: \(candidate.mounts.isEmpty ? "(not recorded)" : candidate.mounts.joined(separator: ", "))")
            lines.append("  Data: distortion \(candidate.components.sampleCounts[0]), chromatic aberration \(candidate.components.sampleCounts[1]), vignetting \(candidate.components.sampleCounts[2]) samples; calibrated \(range)\(apertures)")
            if let kind = candidate.aliasKind { lines.append("  Alias kind: \(kind.rawValue)\(candidate.confirmed ? " (confirmed by you)" : " (not confirmed)")") }
            if let evidence = candidate.aliasEvidence { lines.append("  Evidence: \(evidence)") }
            if let mismatch = candidate.bodyMismatch { lines.append("  Calibration body: \(mismatch)") }
            for caveat in candidate.caveats { lines.append("  Note: \(caveat)") }
        }
        if let resolved = report.resolved {
            if let distortion = resolved.distortion {
                lines.append("Resolved distortion: \(distortion.model) [\(distortion.terms.map(coefficient).joined(separator: ", "))], real focal \(number(distortion.realFocal)) mm")
            }
            if let tca = resolved.chromaticAberration {
                lines.append("Resolved chromatic aberration: \(tca.model) [\(tca.terms.map(coefficient).joined(separator: ", "))]")
            }
            if let vignetting = resolved.vignetting {
                lines.append("Resolved vignetting: \(vignetting.model) [\(vignetting.terms.map(coefficient).joined(separator: ", "))]")
            }
            for flag in resolved.flags { lines.append("Flag: \(flagText(flag))") }
        }
        for status in report.components {
            lines.append("\(status.component.displayName): \(componentLine(status))")
            if let dispute = status.dispute { lines.append("  Disputed: \(dispute)") }
        }
        if report.outcome.selected != nil {
            lines.append(report.hasQualificationEvidence
                ? "Qualification: the profile manifest holds Q02 evidence for the components labeled qualified."
                : "Qualification: no Q02 evidence. Every component is \(unqualifiedLabel).")
        }
        lines.append(statusOnlyNote)
        lines.append("Vignetting route: E-VIG not measured; the gain is applied on the materialized linear surface (route B, provisional).")
        return lines
    }

    public static func matchPath(_ outcome: LensMatchOutcome) -> String {
        switch outcome {
        case .unidentified(.noLensModel): "not identified (the file has no lens name)"
        case .unidentified(.noCameraData): "not identified (the file has no camera make or model)"
        case .unidentified(.cameraNotInDatabase): "not identified (camera not in the database)"
        case .unidentified(.cameraAmbiguous): "not identified (camera matches several database entries)"
        case .exact(let candidate): candidate.sourceKind == .userLCP ? "imported profile for exactly this camera and lens" : "exact identity on the camera's own mount"
        case .confirmed: "a profile you confirmed (never applied without your confirmation)"
        case .ambiguous: "several exact matches"
        case .candidatesNeedConfirmation: "exact model, offered only (other mount, adapter or other body); not confirmed"
        case .noEntry: "no entry with this exact lens name"
        }
    }

    public static func flagText(_ flag: LensResolutionFlag) -> String {
        switch flag {
        case .focusDistanceAssumed: "focus distance assumed far (the file records none)"
        case .distortionOutsideCalibratedRange: "distortion: focal length outside the calibrated range; the nearest sample is used"
        case .chromaticAberrationOutsideCalibratedRange: "chromatic aberration: focal length outside the calibrated range; the nearest sample is used"
        case .vignettingOutsideCalibratedRange: "vignetting: focal length, aperture or distance outside the calibrated range"
        case .vignettingNoNearbySample: "vignetting: no calibration sample near this focal length and aperture"
        case .noFocalLength: "the file records no focal length; nothing can be resolved"
        case .noAperture: "the file records no aperture; vignetting cannot be resolved"
        case .unsupportedModel: "the profile uses a model this build cannot evaluate"
        case .lcpConventionUnverified: "imported LCP: image-centre convention (observed on your own profiles) and sub-profile choice are unverified"
        case .lcpSensorUnknown: "imported LCP records no sensor format: no cross-sensor rescale was applied"
        case .focalFromProfile: "the file records no focal length: the prime's calibrated focal length is used"
        }
    }

    static func databaseProblem(_ code: PhotoErrorCode) -> String {
        switch code {
        case .missingProfile: "it is not included in this build"
        case .integrityFailure: "its files failed the integrity check"
        default: "it could not be read"
        }
    }

    /// Up to four significant decimals without trailing zeros ("1.613", "40", "5.6").
    static func number(_ value: Double) -> String {
        var text = String(format: "%.4f", value)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    static func coefficient(_ value: Double) -> String {
        String(format: "%.7g", value)
    }
}
