import Foundation

// S18: what the app knows about a camera look besides its numbers — its labels, where it applies
// and whether this copy of the app can render it (S18 brief sections 2 and 3). The store that
// loads and verifies look files is PhotoImaging's `CameraLookStore`; these are the values it
// publishes, so PhotoApplication and the UI never see a table or a file.

/// Where a look came from (document 11 groups; look file `provenance.source`). S18 ships
/// project-made looks only; an Adobe profile is never a source (ADR-031 item 5).
public enum CameraLookSource: String, Sendable, Hashable, Codable, CaseIterable {
    case projectMade = "project-made"
    case publicDomain = "public-domain"
    case userMade = "user-made"
}

/// `qualified` only with Q16 evidence; otherwise `unqualified` (docs/31; ADR-054 item 4 precedent).
public enum CameraLookQualificationStatus: String, Sendable, Hashable, Codable, CaseIterable {
    case qualified
    case unqualified
}

/// The held-out numbers a qualified look carries (S18d adds them with the Q16 evidence; nil
/// until then, shown as "not evaluated").
public struct CameraLookEvaluation: Sendable, Hashable {
    public let photos: Int
    public let medianDeltaE00: Double
    public let p95DeltaE00: Double

    public init(photos: Int, medianDeltaE00: Double, p95DeltaE00: Double) {
        self.photos = photos
        self.medianDeltaE00 = medianDeltaE00
        self.p95DeltaE00 = p95DeltaE00
    }
}

/// One look this copy of the app can render: its identity, labels and applicability.
public struct CameraLookDescriptor: Sendable, Hashable, Identifiable {
    public let reference: CameraLookReference
    /// "Faithful (matched)"; a test look always ends in "(synthetic)".
    public let displayName: String
    /// "Faithful".
    public let style: String
    /// The camera the look is for (Exif make and model, compared case-insensitively with white
    /// space collapsed, exactly: ``LensRules/normalized(_:)``).
    public let make: String
    public let model: String
    /// The provider whose rendering the look was fitted on.
    public let providerID: String
    /// The provider decoder versions the look was **fitted on**: its qualification scope, not a lock.
    public let decoderVersions: [String]
    public let source: CameraLookSource
    public let license: String
    public let qualification: CameraLookQualificationStatus
    /// The Q16 evidence id; nil or empty means unqualified, whatever the file says.
    public let evidence: String?
    /// The OS build the fit ran on (look file `provenance.osRawIdentity`).
    public let fittedOSBuild: String
    public let evaluation: CameraLookEvaluation?
    /// The imported profile names this look may stand in for (S18c; empty for an experimental
    /// or test look).
    public let substitutes: [String]
    /// Loaded from the test-launch folder (ADR-083 item 2): never bundled, always labelled synthetic.
    public let isTestLook: Bool

    public var id: String { reference.token }

    public init(
        reference: CameraLookReference, displayName: String, style: String, make: String, model: String, providerID: String,
        decoderVersions: [String], source: CameraLookSource, license: String, qualification: CameraLookQualificationStatus,
        evidence: String?, fittedOSBuild: String, evaluation: CameraLookEvaluation? = nil, substitutes: [String] = [],
        isTestLook: Bool = false
    ) {
        self.reference = reference
        self.displayName = isTestLook ? CameraLookText.syntheticName(displayName) : displayName
        self.style = style
        self.make = make
        self.model = model
        self.providerID = providerID
        self.decoderVersions = decoderVersions
        self.source = source
        self.license = license
        // Hard rule 6 (brief section 0): `qualified` appears only with evidence.
        let hasEvidence = !(evidence ?? "").isEmpty
        self.qualification = hasEvidence && !isTestLook ? qualification : .unqualified
        self.evidence = hasEvidence ? evidence : nil
        self.fittedOSBuild = fittedOSBuild
        self.evaluation = evaluation
        self.substitutes = substitutes
        self.isTestLook = isTestLook
    }

    /// Whether the look is for this camera (exact make and model after normalization).
    public func matchesCamera(make: String?, model: String?) -> Bool {
        guard let make, let model else { return false }
        return LensRules.normalized(make) == LensRules.normalized(self.make) && LensRules.normalized(model) == LensRules.normalized(self.model)
    }

    /// Whether the look was fitted on this decoder version.
    public func isVerified(forDecoder version: String?) -> Bool {
        guard let version else { return false }
        return decoderVersions.contains(version)
    }
}

/// Why a look cannot be used on a photo (brief sections 2 and 7; operator sheet "Failure behavior").
public enum CameraLookInapplicableReason: Sendable, Hashable {
    /// A rendered file (JPEG, HEIC, TIFF, PNG): it has no profile choice.
    case renderedFile
    /// The look is for another camera.
    case otherCamera(lookCamera: String)
    /// The photo's camera is not recorded, so the look's camera cannot be confirmed.
    case cameraUnknown
    /// The photo is decoded by another provider than the look was fitted on.
    case otherProvider

    /// A reason token (1…64 printable ASCII bytes) for batch notes and ledgers.
    public var token: String {
        switch self {
        case .renderedFile: "profileRawOnly"
        case .otherCamera: "profileOtherCamera"
        case .cameraUnknown: "profileCameraUnknown"
        case .otherProvider: "profileOtherProvider"
        }
    }
}

/// What this copy of the app can do with a recipe's look reference.
public enum CameraLookResolution: Sendable, Hashable {
    /// No `cameraLook` operation: Apple's native rendering.
    case native
    case available(CameraLookDescriptor)
    /// The store has no look with these exact bytes (another id, version or content). The photo
    /// is **not rendered**; it is never shown or exported as Apple native (hard rule 5).
    case missing(CameraLookReference)
    /// The store has a file for this look that failed its integrity or validation checks. Same
    /// visible state as missing, with the reason.
    case damaged(CameraLookReference, reason: String)

    public var descriptor: CameraLookDescriptor? {
        if case .available(let descriptor) = self { return descriptor }
        return nil
    }

    /// The look is referenced but cannot be rendered by this copy.
    public var isUnavailable: Bool {
        switch self {
        case .native, .available: false
        case .missing, .damaged: true
        }
    }
}

/// A look file the store found but refused (tampered bytes, a manifest hash that does not match,
/// a failed validation rule). It is listed so the UI can say why a look is not offered; it is
/// never rendered and never replaced by another look.
public struct CameraLookRefusal: Sendable, Hashable {
    /// The look's id and version as the manifest states them ("some.look v1").
    public let name: String
    /// The manifest row's id and version, when the row itself could be read.
    public let id: String?
    public let version: Int?
    public let reason: String

    public init(name: String, id: String? = nil, version: Int? = nil, reason: String) {
        self.name = name
        self.id = id
        self.version = version
        self.reason = reason
    }
}

/// Everything the look store verified at first use, as one value: the looks this copy can render
/// and the look files it refused. The UI and the commands work on a snapshot; they never see a
/// table or a file.
public struct CameraLookCatalogSnapshot: Sendable, Hashable {
    /// Sorted by camera, then name, then version.
    public let looks: [CameraLookDescriptor]
    public let refused: [CameraLookRefusal]

    public init(looks: [CameraLookDescriptor], refused: [CameraLookRefusal] = []) {
        self.looks = looks.sorted {
            ($0.make, $0.model, $0.displayName, $0.reference.version) < ($1.make, $1.model, $1.displayName, $1.reference.version)
        }
        self.refused = refused
    }

    /// No look is bundled and none was loaded: only Apple native is offered.
    public static let empty = CameraLookCatalogSnapshot(looks: [])

    /// What this copy can do with a recipe's look: the exact bytes (id, version and hash), or
    /// missing, or damaged when a file for that id and version was refused. Never another look.
    public func resolution(for values: CameraLookValues) -> CameraLookResolution {
        guard let reference = values.look else { return .native }
        if let match = looks.first(where: { $0.reference == reference }) { return .available(match) }
        if let refusal = refused.first(where: { $0.id == reference.id && $0.version == reference.version }) {
            return .damaged(reference, reason: refusal.reason)
        }
        return .missing(reference)
    }

    /// The looks for this camera, newest version of each id only (the Profile menu's entries).
    public func looks(make: String?, model: String?) -> [CameraLookDescriptor] {
        var newest: [String: CameraLookDescriptor] = [:]
        for look in looks where look.matchesCamera(make: make, model: model) {
            if let known = newest[look.reference.id], known.reference.version >= look.reference.version { continue }
            newest[look.reference.id] = look
        }
        return newest.values.sorted { ($0.displayName, $0.reference.id) < ($1.displayName, $1.reference.id) }
    }

    /// The cameras that have at least one non-test look, as (make, model) of the newest look each
    /// (Settings ▸ Camera Defaults lists one row per camera). A test look's camera is listed only
    /// when `includingTestLooks` (a UI-test launch).
    public func camerasWithLooks(includingTestLooks: Bool) -> [CameraLookDescriptor] {
        var byCamera: [String: CameraLookDescriptor] = [:]
        for look in looks where includingTestLooks || !look.isTestLook {
            let key = CameraDefaults.key(make: look.make, model: look.model)
            if let known = byCamera[key], known.reference.version >= look.reference.version { continue }
            byCamera[key] = look
        }
        return byCamera.values.sorted { ($0.make, $0.model) < ($1.make, $1.model) }
    }
}

/// The applicability rule, in one place (brief section 2 "Profiles offered for a photo").
public enum CameraLookApplicability {
    /// nil when `descriptor` can be used on a photo of this camera, provider and source kind.
    /// The decoder version is deliberately not part of it: a look renders on a decoder it was not
    /// fitted on and every label says "not verified for decoder N".
    public static func reason(
        _ descriptor: CameraLookDescriptor, make: String?, model: String?, providerID: String?, isRendered: Bool
    ) -> CameraLookInapplicableReason? {
        if isRendered { return .renderedFile }
        guard let model, !model.isEmpty else { return .cameraUnknown }
        if let make, !make.isEmpty {
            guard descriptor.matchesCamera(make: make, model: model) else { return .otherCamera(lookCamera: descriptor.model) }
        } else {
            // The render engine knows only the model (its source handle carries no make).
            guard LensRules.normalized(model) == LensRules.normalized(descriptor.model) else { return .otherCamera(lookCamera: descriptor.model) }
        }
        if let providerID, providerID != descriptor.providerID { return .otherProvider }
        return nil
    }
}

/// **Every user-visible string of the camera-look feature, and its default-off setting, in one
/// place** (ADR-083: the user's answers U18-1…13 are open; an answer changes this file only).
///
/// Rules (brief section 2; hard rules 1, 2, 6): our own rendering never carries an Adobe name;
/// every look label states its source; `qualified` appears only with evidence; no string claims
/// colour accuracy or equality with any other raw converter.
public enum CameraLookText {
    // MARK: Defaults (U18-8)

    /// Whether a camera that has a bundled look starts new photos with it when the user never
    /// chose. Proposed default: off — the user switches it on in Settings ▸ Camera Defaults.
    public static let newPhotosStartWithLookByDefault = false

    // MARK: Names (U18-9)

    public static let rowTitle = "Profile"
    /// The history and report name of no look.
    public static let nativeName = "Apple native"
    public static let appleGroupTitle = "Apple"
    public static let matchedGroupTitle = "Matched to this camera"
    public static let renderedRowText = "Embedded color profile"
    public static let syntheticSuffix = "(synthetic)"

    /// "Apple native (RAW 8)": `decoder` is the version the photo resolves (its pin, or the
    /// current default when never edited); without one the plain name.
    public static func nativeTitle(decoder: String?) -> String {
        guard let decoder, !decoder.isEmpty else { return nativeName }
        return "\(nativeName) (RAW \(decoder))"
    }

    /// A test look's name always ends in "(synthetic)".
    public static func syntheticName(_ name: String) -> String {
        name.hasSuffix(syntheticSuffix) ? name : "\(name) \(syntheticSuffix)"
    }

    /// "No matched look for Canon EOS R10".
    public static func noMatchedLook(model: String?) -> String {
        guard let model, !model.isEmpty else { return "No matched look for this camera" }
        return "No matched look for \(model)"
    }

    // MARK: Labels

    /// "project-made" (the status line) and the long form (the popover and reports).
    public static func sourceLabel(_ source: CameraLookSource) -> String { source.rawValue }

    public static func sourceDescription(_ descriptor: CameraLookDescriptor) -> String {
        if descriptor.isTestLook { return "synthetic test data made by this project; not a camera look" }
        switch descriptor.source {
        case .projectMade: return "project-made: fitted to this camera's own JPEGs; contains no Canon or Adobe data"
        case .publicDomain: return "public domain"
        case .userMade: return "made by you"
        }
    }

    /// "unqualified" or "qualified".
    public static func qualificationLabel(_ descriptor: CameraLookDescriptor) -> String { descriptor.qualification.rawValue }

    /// The reason next to `unqualified`, or the held-out numbers next to `qualified`.
    public static func qualificationDetail(_ descriptor: CameraLookDescriptor) -> String {
        if descriptor.isTestLook { return "unqualified: synthetic test look, not fitted to any camera" }
        switch descriptor.qualification {
        case .unqualified:
            return "unqualified: the fidelity check against the camera's own JPEGs has not passed"
        case .qualified:
            guard let evaluation = descriptor.evaluation else { return "qualified (evidence \(descriptor.evidence ?? "recorded"))" }
            return "qualified: held-out median ΔE00 \(number(evaluation.medianDeltaE00)), 95th percentile \(number(evaluation.p95DeltaE00)) against the camera JPEG on \(evaluation.photos) photos"
        }
    }

    /// " · not verified for decoder 7" when the photo's decoder is not one the look was fitted on.
    public static func decoderCaveat(_ descriptor: CameraLookDescriptor, decoder: String?) -> String? {
        guard let decoder, !decoder.isEmpty, !descriptor.isVerified(forDecoder: decoder) else { return nil }
        return "not verified for decoder \(decoder)"
    }

    /// The status line under the menu: "Canon EOS R7 · project-made · unqualified" (plus the
    /// decoder caveat).
    public static func statusLine(_ descriptor: CameraLookDescriptor, decoder: String?) -> String {
        var parts = [descriptor.model, sourceLabel(descriptor.source), qualificationLabel(descriptor)]
        if let caveat = decoderCaveat(descriptor, decoder: decoder) { parts.append(caveat) }
        return parts.joined(separator: " · ")
    }

    /// The status line of Apple native: "Apple's own rendering · no camera look".
    public static let nativeStatusLine = "Apple's own rendering · no camera look"

    /// "Faithful (matched) v1 (unqualified)" (the coverage line and reports).
    public static func coverageName(_ descriptor: CameraLookDescriptor, decoder: String?) -> String {
        var text = "\(descriptor.displayName) v\(descriptor.reference.version) (\(qualificationLabel(descriptor)))"
        if let caveat = decoderCaveat(descriptor, decoder: decoder) { text += " · \(caveat)" }
        return text
    }

    /// The coverage line's colour part for Apple native.
    public static let nativeCoverage = "Apple native color"

    public static let accuracyDisclaimer = "No absolute color accuracy is claimed."
    public static let notLightroomDisclaimer = "This is not Lightroom's Camera Faithful."
    public static let nativeInfo = "Apple's native rendering of this RAW file, as decoded by the system. No camera look is applied."

    /// The ⓘ popover of a look: id, version, hash prefix, what it was fitted on, the held-out
    /// numbers (or "not evaluated"), the licence and the two disclaimers.
    public static func infoLines(_ descriptor: CameraLookDescriptor, decoder: String?) -> [String] {
        var lines = [
            "\(descriptor.displayName) · version \(descriptor.reference.version) · \(descriptor.make) \(descriptor.model)",
            "Look: \(descriptor.reference.id) v\(descriptor.reference.version) (\(String(descriptor.reference.sha256.hex.prefix(12))))",
            "Source: \(sourceDescription(descriptor))",
            "Fitted on: Apple RAW decoder \(descriptor.decoderVersions.joined(separator: ", ")), macOS build \(descriptor.fittedOSBuild)",
        ]
        if let evaluation = descriptor.evaluation {
            lines.append("Photos: \(evaluation.photos); held-out ΔE00 against the camera JPEG: median \(number(evaluation.medianDeltaE00)), 95th percentile \(number(evaluation.p95DeltaE00))")
        } else {
            lines.append("Held-out ΔE00 against the camera JPEG: not evaluated")
        }
        lines.append("Status: \(qualificationDetail(descriptor))")
        if let caveat = decoderCaveat(descriptor, decoder: decoder) { lines.append("This photo: \(caveat)") }
        lines.append("License: \(descriptor.license)")
        lines.append(accuracyDisclaimer)
        if !descriptor.isTestLook { lines.append(notLightroomDisclaimer) }
        return lines
    }

    // MARK: Missing and refused looks

    public static let useNativeTitle = "Use Apple Native"

    /// "canon-eos-r7.faithful v1": how a look this copy does not have is named (its display name
    /// is in the look file, which is exactly what is missing).
    public static func referenceName(_ reference: CameraLookReference) -> String {
        "\(reference.id) v\(reference.version)"
    }

    /// "Not rendered — this photo uses camera look canon-eos-r7.faithful v1, which this copy of
    /// TruongRoom does not include".
    public static func missing(_ reference: CameraLookReference) -> String {
        "Not rendered — this photo uses camera look \(referenceName(reference)), which this copy of TruongRoom does not include"
    }

    public static func damaged(_ reference: CameraLookReference, reason: String) -> String {
        "Not rendered — camera look \(referenceName(reference)) failed its integrity check (\(reason)); it is never replaced by another rendering"
    }

    /// The reason of a resolution that cannot render, or nil.
    public static func unavailableText(_ resolution: CameraLookResolution) -> String? {
        switch resolution {
        case .native, .available: nil
        case .missing(let reference): missing(reference)
        case .damaged(let reference, let reason): damaged(reference, reason: reason)
        }
    }

    /// The same as a render or export diagnostic (no path, no quote: `PhotoError` sanitizes both).
    public static func missingDiagnostic(_ reference: CameraLookReference) -> String {
        "camera look \(referenceName(reference)) is not included in this copy of TruongRoom; the photo is not rendered"
    }

    public static func damagedDiagnostic(_ reference: CameraLookReference) -> String {
        "camera look \(referenceName(reference)) failed its integrity check; the photo is not rendered"
    }

    /// "TEST LOOK A (synthetic) is not offered: its file failed the integrity check".
    public static func refusal(_ refusal: CameraLookRefusal) -> String {
        "Camera look \(refusal.name) is not offered: \(refusal.reason)"
    }

    // MARK: Inapplicable

    /// The row's reason on a photo that has no profile choice, or why a look is not offered.
    public static func inapplicable(_ reason: CameraLookInapplicableReason, lookName: String) -> String {
        switch reason {
        case .renderedFile: "Camera looks apply to RAW files; this file's own color profile is used"
        case .otherCamera(let camera): "\(lookName) is for \(camera)"
        case .cameraUnknown: "\(lookName) cannot be used: this photo's camera is not recorded"
        case .otherProvider: "\(lookName) was fitted on another RAW decoder provider"
        }
    }

    /// "Not rendered — Faithful (matched) is for Canon EOS R7": the status line of a photo whose
    /// recipe has a look that does not apply to it (another camera, another provider). The look is
    /// in this copy; it is refused for this photo and never replaced by another rendering.
    public static func notRendered(_ reason: CameraLookInapplicableReason, lookName: String) -> String {
        "Not rendered — \(inapplicable(reason, lookName: lookName))"
    }

    /// "Profile skipped: Faithful (matched) is for Canon EOS R7" (Paste, Sync and defaults).
    public static func skipped(_ reason: CameraLookInapplicableReason, lookName: String) -> String {
        "Profile skipped: \(inapplicable(reason, lookName: lookName))"
    }

    public static func renderDiagnostic(_ reason: CameraLookInapplicableReason) -> String {
        switch reason {
        case .renderedFile: "a camera look applies to RAW files only; the photo is not rendered"
        case .otherCamera: "the recipe's camera look is for another camera; the photo is not rendered"
        case .cameraUnknown: "the recipe has a camera look but the photo's camera is not recorded; the photo is not rendered"
        case .otherProvider: "the recipe's camera look was fitted on another RAW provider; the photo is not rendered"
        }
    }

    // MARK: History and defaults

    /// "Profile: Faithful (matched)" / "Profile: Apple native".
    public static func historyLabel(displayName: String) -> String { "\(rowTitle): \(displayName)" }

    /// The recovered-step label when only the look differs (launch recovery has no display name).
    public static func recoveredLabel(to values: CameraLookValues) -> String {
        values.isIdentity ? historyLabel(displayName: nativeName) : rowTitle
    }

    public static let importDefaultsLabel = "Import Defaults"
    public static let cameraDefaultLabel = "Camera Default"
    public static let applyCameraDefaultMenuTitle = "Apply Camera Default to Selected"
    public static let cameraDefaultsPaneTitle = "Camera Defaults"
    public static let cameraDefaultsPaneEmpty = "No camera has a matched look in this copy of TruongRoom. New photos start with Apple's native rendering."
    public static let cameraDefaultsCorrupt = "The camera defaults file could not be read, so camera defaults are off. Changing a default here writes a new file."

    /// "Start new photos with Faithful (matched)".
    public static func defaultCheckbox(lookName: String) -> String { "Start new photos with \(lookName)" }

    /// "2 photos started with Faithful (matched)" (the import report).
    public static func importReport(count: Int, lookName: String) -> String {
        "\(count) photo\(count == 1 ? "" : "s") started with \(lookName)"
    }

    /// "Import defaults finished after a restart: 300 photos": the import summary after an
    /// import-defaults step that a quit, a kill or a catalog close interrupted went on at the next
    /// open. The count is the photos that got their defaults in that continuation.
    public static func importDefaultsResumed(count: Int) -> String {
        "Import defaults finished after a restart: \(count) photo\(count == 1 ? "" : "s")"
    }

    static func number(_ value: Double) -> String { String(format: "%.1f", value) }

    /// The strings above that name our own rendering or its labels, for the "no Adobe name for
    /// our own rendering" scan (U-2). The one sentence that names Lightroom's profile is the
    /// disclaimer that says the look is **not** it.
    public static var ownRenderingNames: [String] {
        [rowTitle, nativeName, appleGroupTitle, matchedGroupTitle, renderedRowText, nativeStatusLine, nativeCoverage, nativeInfo,
         useNativeTitle, importDefaultsLabel, cameraDefaultLabel, applyCameraDefaultMenuTitle, cameraDefaultsPaneTitle,
         cameraDefaultsPaneEmpty, cameraDefaultsCorrupt, nativeTitle(decoder: "8"), noMatchedLook(model: nil)]
    }
}
