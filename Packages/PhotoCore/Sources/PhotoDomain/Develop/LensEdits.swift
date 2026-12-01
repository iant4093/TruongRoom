import Foundation

/// Why a lens assignment was written (its history label; S17 brief section 5 commands
/// `assignLens`, `setLensAperture`, `updateLensCorrections`, `applyLensRules`).
public enum LensAssignStep: String, Sendable, Hashable, Codable, CaseIterable {
    /// Assign Lens…, or choosing a profile in the panel (turns the corrections on).
    case assign
    /// The per-photo aperture of a lens without lens data ("Aperture f/1.2 (entered)").
    case aperture
    /// The per-photo focal length of a lens without lens data.
    case focal
    /// "Update Lens Corrections to Current Database": the same profile re-resolved.
    case update
    /// "Apply Lens Defaults": the exact match or a rule (turns the corrections on).
    case defaults
    /// A lens rule applied (turns the corrections on).
    case rule
    /// The assigned profile removed (back to Auto with no profile).
    case remove
    /// Enable Profile Corrections on a photo without a profile: its defaults resolved and switched on.
    case enable

    public var historyLabel: String {
        switch self {
        case .assign: "Lens Profile"
        case .aperture: "Lens Aperture"
        case .focal: "Lens Focal Length"
        case .update: "Update Lens Correction"
        case .defaults: "Lens Defaults"
        case .rule: "Lens Rule"
        case .remove: "Remove Lens Profile"
        case .enable: "Enable Profile Corrections"
        }
    }

    /// Whether the step switches Enable Profile Corrections on (nil keeps it).
    var enables: Bool? {
        switch self {
        case .assign, .defaults, .rule, .enable: true
        case .aperture, .focal, .update, .remove: nil
        }
    }
}

/// One Lens Corrections edit (`edit.lens`; S17 brief section 5). Each is one history step and one
/// revision. A patch that changes geometry carries the source size, so the command can refit the
/// crop when its Constrain flag is on (constrain is resolved at edit time; the render never runs
/// the solver; ADR-067).
///
/// Every patch is applied to the photo's predicted head, so gestures on different rows that queue
/// behind each other compose (the amounts are kept by an assignment; an assignment is kept by an
/// amount drag).
public enum LensEdit: Sendable, Hashable {
    /// Enable Profile Corrections on or off.
    case setEnabled(Bool, source: GeometrySourceSize?)
    /// A new profile assignment (its resolved terms computed by the app before the command).
    case assign(LensAssignment, LensAssignStep, source: GeometrySourceSize?)
    /// The assigned profile removed.
    case removeProfile(source: GeometrySourceSize?)
    /// One profile amount (0…200).
    case setScale(LensScaleField, Int, source: GeometrySourceSize?)
    /// One Manual-tab control.
    case setManual(LensManualField, Int, source: GeometrySourceSize?)
    /// S17c: Remove Chromatic Aberration on or off (`setCAAuto`). `estimate` is the photo's estimate
    /// when Develop already has it (stored with the switch); nil keeps the photo's own stored one.
    case setCAAuto(Bool, estimate: CAAutoResolution?)
    /// S17d: one Defringe row (`setDefringe`): the field's new value, relative to the predicted head
    /// (a hue endpoint is clamped to the colour's other endpoint there).
    case setDefringe(DefringeField, Int)
    /// S17d: the fringe eyedropper's step: one colour's amount and hue window set together.
    case sampleDefringe(DefringeColor, DefringeWindow)

    public var label: String {
        switch self {
        case .setEnabled(let on, _): on ? "Enable Profile Corrections" : "Disable Profile Corrections"
        case .assign(_, let step, _): step.historyLabel
        case .removeProfile: LensAssignStep.remove.historyLabel
        case .setScale(let field, _, _): field.historyLabel
        case .setManual(let field, _, _): field.historyLabel
        case .setCAAuto: LensEditLabels.removeChromaticAberration
        case .setDefringe(let field, _): field.historyLabel
        case .sampleDefringe(let color, _): color.sampleLabel
        }
    }

    var source: GeometrySourceSize? {
        switch self {
        case .setEnabled(_, let source), .assign(_, _, let source), .removeProfile(let source), .setScale(_, _, let source),
             .setManual(_, _, let source):
            source
        // Lateral CA moves red and blue only; the coverage follows green, so the crop never refits.
        case .setCAAuto:
            nil
        // S17d: Defringe changes chroma only; the frame and its coverage stay, so the crop never refits.
        case .setDefringe, .sampleDefringe:
            nil
        }
    }

    /// The recipe with this edit applied: the lens operations changed, and the crop refitted when
    /// its Constrain flag is on and the source size is known.
    public func applied(to recipe: DevelopRecipe) -> DevelopRecipe {
        var profile = recipe.lensProfile
        var manual = recipe.lensManual
        var caAuto = recipe.caAuto
        var defringe = recipe.defringe
        switch self {
        case .setEnabled(let on, _):
            profile = profile.with(enabled: on)
        case .assign(let assignment, let step, _):
            profile = profile.with(assignment, enable: step.enables)
            // S17c: Apply Lens Defaults also switches Remove Chromatic Aberration on for a photo that
            // holds no choice yet (the batch's rule, `LensCADefaults`, for one photo).
            if step == .defaults, caAuto.isRecipeIdentity { caAuto = .defaultForNewPhotos }
        case .removeProfile:
            profile = profile.withoutProfile
        case .setScale(let field, let value, _):
            profile = profile.with(field, value)
        case .setManual(let field, let value, _):
            manual = manual.with(field, value)
        case .setCAAuto(let on, let estimate):
            caAuto = caAuto.with(enabled: on)
            // ADR-131: only an estimate of the operation's own version is stored (versions never cross).
            if let estimate, caAuto.resolved == nil, estimate.version == caAuto.version { caAuto = caAuto.with(resolved: estimate) }
        case .setDefringe(let field, let value):
            defringe = defringe.with(field, value)
        case .sampleDefringe(let color, let window):
            // A window that is not valid (never built by the app) changes nothing.
            defringe = defringe.with(color, window) ?? defringe
        }
        var updated = recipe.with(lensProfile: profile).with(lensManual: manual).with(caAuto: caAuto).with(defringe: defringe)
        if let source, updated.crop.constrain {
            updated = updated.with(crop: CropEditing.resolved(
                updated.crop, sourceWidth: source.width, sourceHeight: source.height, perspective: updated.perspective, lens: updated.values.lens
            ))
        }
        return updated
    }
}

extension LensEdit: Encodable {
    enum CodingKeys: String, CodingKey {
        case amount, assignment, color, edit, estimate, field, hueHi, hueLo, on, source, step, value
    }

    private struct AssignmentPayload: Encodable {
        let assignment: LensAssignment

        enum CodingKeys: String, CodingKey {
            case profile, resolved, selection, shot
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(LensProfileReferenceEncoding(assignment.profile), forKey: .profile)
            try container.encode(assignment.resolved.map(LensResolutionEncoding.init), forKey: .resolved)
            try container.encode(LensSelectionEncoding(assignment.selection), forKey: .selection)
            try container.encode(LensShotEncoding(assignment.shot), forKey: .shot)
        }
    }

    /// `{"edit":"setScale","field":"distortion","source":{"h":4640,"w":6960},"value":120}`,
    /// `{"edit":"setEnabled","on":true,"source":…}`, `{"edit":"assign","assignment":{…},"source":…,"step":"aperture"}`,
    /// `{"edit":"removeProfile","source":…}`, `{"edit":"setManual","field":"vignettingMidpoint","source":…,"value":30}`
    /// (`source` null when the patch carries no size).
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .setEnabled(let on, let source):
            try container.encode("setEnabled", forKey: .edit)
            try container.encode(on, forKey: .on)
            try container.encode(source, forKey: .source)
        case .assign(let assignment, let step, let source):
            try container.encode(AssignmentPayload(assignment: assignment), forKey: .assignment)
            try container.encode("assign", forKey: .edit)
            try container.encode(source, forKey: .source)
            try container.encode(step.rawValue, forKey: .step)
        case .removeProfile(let source):
            try container.encode("removeProfile", forKey: .edit)
            try container.encode(source, forKey: .source)
        case .setScale(let field, let value, let source):
            try container.encode("setScale", forKey: .edit)
            try container.encode(field.rawValue, forKey: .field)
            try container.encode(source, forKey: .source)
            try container.encode(value, forKey: .value)
        case .setManual(let field, let value, let source):
            try container.encode("setManual", forKey: .edit)
            try container.encode(field.rawValue, forKey: .field)
            try container.encode(source, forKey: .source)
            try container.encode(value, forKey: .value)
        case .setCAAuto(let on, let estimate):
            // `{"edit":"setCAAuto","estimate":null,"on":true}` (S17c).
            try container.encode("setCAAuto", forKey: .edit)
            try container.encode(estimate.map(CAAutoResolutionEncoding.init), forKey: .estimate)
            try container.encode(on, forKey: .on)
        case .setDefringe(let field, let value):
            // `{"edit":"setDefringe","field":"purpleAmount","value":5}` (S17d).
            try container.encode("setDefringe", forKey: .edit)
            try container.encode(field.rawValue, forKey: .field)
            try container.encode(value, forKey: .value)
        case .sampleDefringe(let color, let window):
            // `{"amount":5,"color":"purple","edit":"sampleDefringe","hueHi":62,"hueLo":42}` (S17d).
            try container.encode(window.amount, forKey: .amount)
            try container.encode(color.rawValue, forKey: .color)
            try container.encode("sampleDefringe", forKey: .edit)
            try container.encode(window.hueHi, forKey: .hueHi)
            try container.encode(window.hueLo, forKey: .hueLo)
        }
    }
}

/// The recovered-step label of a lens change (launch recovery names a step from the recipes alone).
public enum LensEditLabels {
    /// S17c: the history label of the switch (S17 brief section 5), on and off alike.
    public static let removeChromaticAberration = "Remove Chromatic Aberration"
    /// S17d: the label of a Defringe change that is neither one row nor one colour's sample.
    public static let defringeLabel = "Defringe"

    /// S17d: "Purple Amount" / "Green Hue" for one Defringe row, "Sample Purple Fringe" for one
    /// colour's window and amount together. "Distortion Amount" when exactly one amount changed, "Manual Distortion" (etc.) when exactly
    /// one manual control changed, "Enable/Disable Profile Corrections" for the switch alone, "Lens
    /// Profile" for a new assignment, else "Lens Corrections".
    public static func gestureLabel(from base: DevelopRecipe, to recipe: DevelopRecipe) -> String {
        let before = base.lensProfile, after = recipe.lensProfile
        let manualChanged = LensManualField.allCases.filter { base.lensManual[$0] != recipe.lensManual[$0] }
        let scalesChanged = LensScaleField.allCases.filter { before.scales[$0] != after.scales[$0] }
        let assignmentChanged = before.profile != after.profile || before.resolved != after.resolved || before.selection != after.selection
            || before.shot != after.shot
        let enableChanged = before.enabled != after.enabled
        // S17d: a Defringe change alone: one field is its row's label; several fields of one colour
        // are the eyedropper's step; anything else "Defringe". With another lens change, "Lens Corrections".
        let defringeChanged = DefringeField.allCases.filter { base.defringe[$0] != recipe.defringe[$0] }
        if !defringeChanged.isEmpty {
            let onlyDefringe = base.lensProfile == recipe.lensProfile && base.lensManual == recipe.lensManual
                && base.caAuto.enabled == recipe.caAuto.enabled
            guard onlyDefringe else { return "Lens Corrections" }
            if defringeChanged.count == 1 { return defringeChanged[0].historyLabel }
            let colors = Set(defringeChanged.map(\.color))
            if colors.count == 1, let color = colors.first { return color.sampleLabel }
            return defringeLabel
        }
        // S17c: the switch alone (its estimate may be stored with it).
        let caChanged = base.caAuto.enabled != recipe.caAuto.enabled
        if caChanged {
            return !assignmentChanged && !enableChanged && manualChanged.isEmpty && scalesChanged.isEmpty ? removeChromaticAberration : "Lens Corrections"
        }
        if !assignmentChanged, !enableChanged, scalesChanged.isEmpty, manualChanged.count == 1 { return manualChanged[0].historyLabel }
        if !assignmentChanged, !enableChanged, manualChanged.isEmpty, scalesChanged.count == 1 { return scalesChanged[0].historyLabel }
        if !assignmentChanged, enableChanged, manualChanged.isEmpty, scalesChanged.isEmpty {
            return LensEdit.setEnabled(after.enabled, source: nil).label
        }
        if assignmentChanged, manualChanged.isEmpty, scalesChanged.isEmpty {
            if after.profile == nil { return LensAssignStep.remove.historyLabel }
            if before.profile == after.profile, before.shot.fNumber != after.shot.fNumber { return LensAssignStep.aperture.historyLabel }
            if before.profile == after.profile, before.selection == after.selection, before.shot.fNumber == after.shot.fNumber,
               before.shot.focalMM != after.shot.focalMM { return LensAssignStep.focal.historyLabel }
            return LensAssignStep.assign.historyLabel
        }
        return "Lens Corrections"
    }
}
