import Foundation
import PhotoContracts
import PhotoDomain

/// One Develop slider with an integer value (S09 brief section 3): Exposure in hundredths of
/// an EV, a Basic tone field in its own −100…100 units; S08: Temperature in kelvin, Tint in its
/// −150…150 units; S13: the four sharpening fields and the six noise-reduction fields; S14:
/// Texture and Clarity (−100…100). S10 adds the Presence rows and the 32 color mixer rows
/// (8 bands × Hue, Saturation, Luminance, B&W Mix), all −100…100. S11 adds the seven
/// parametric curve fields: four region values (−100…100) and three splits (1…99).
public enum DevelopControl: Sendable, Hashable {
    case exposure
    case tone(ToneField)
    /// S08: a white balance number. Its patch sets the whole white balance, so a gesture on it
    /// carries the other number (the gesture's `companion`; see ``patch(_:companion:)``).
    case whiteBalance(WhiteBalanceField)
    /// S13: one sharpening field (Amount, Radius in tenths of a pixel, Detail, Masking).
    case sharpen(SharpenField)
    /// S13: one field of the provider's noise reduction (a provider-stage control).
    case noiseReduction(NoiseReductionField)
    /// S14: Texture or Clarity (OP-DETAIL-BAND-1).
    case detailBand(DetailBandField)
    /// ADR-130: Dehaze (−100…100), approximate — not matching Lightroom (``DehazeStatus``).
    case dehaze
    /// S10: Saturation or Vibrance.
    case presence(PresenceField)
    /// S10: one band of one color mixer field.
    case mixer(MixerField, HueBand)
    /// S11: one field of the parametric curve (a region value or a split).
    case parametric(ParametricField)
    /// S12: one color grading field (a range's hue, saturation or luminance; Balance; Blending).
    case grade(GradeField)
    /// S15: one post-crop vignette field (its own range and default: `EffectsControls.swift`).
    case vignette(VignetteField)
    /// S15: one grain field (0…100).
    case grain(GrainField)
    /// S16b: one Transform slider (Vertical, Horizontal, Rotate, Aspect, Scale, X/Y Offset).
    case perspective(PerspectiveField)
    /// S17b: one profile amount of the Lens Corrections panel (Distortion, Vignetting; 0…200).
    case lensScale(LensScaleField)
    /// S17b: one Manual-tab control (Distortion −100…100, Vignetting −100…100, Midpoint 0…100).
    case lensManual(LensManualField)
    /// S17d: one Defringe row (an amount 0…20 or a hue endpoint 0…100; OP-DEFRINGE-1, a candidate).
    case defringe(DefringeField)

    /// "exposure", "tone.contrast", … (the slider row's control identifier).
    public var controlID: String {
        switch self {
        case .exposure: ExposureValue.operationID
        case .tone(let field): field.controlID
        case .whiteBalance(let field): field.controlID
        case .sharpen(let field): field.controlID
        case .noiseReduction(let field): field.controlID
        case .detailBand(let field): field.controlID
        case .dehaze: DehazeStatus.controlID
        case .presence(let field): field.controlID
        case .mixer(let field, let band): field.controlID(band)
        case .parametric(let field): field.controlID
        case .grade(let field): field.controlID
        case .vignette(let field): field.controlID
        case .grain(let field): field.controlID
        case .perspective(let field): field.controlID
        case .lensScale(let field): field.controlID
        case .lensManual(let field): field.controlID
        case .defringe(let field): field.controlID
        }
    }

    /// The history label of a gesture on this control ("Exposure", "Contrast"). Named directly, never
    /// through a patch: a white balance patch needs its companion number (B1-A review item 5).
    public var label: String {
        switch self {
        case .exposure: EditPatch.setExposure(.zero).historyLabel
        case .tone(let field): field.label
        case .whiteBalance(let field): (field == .temperature ? WhiteBalanceChange.temperature : .tint).historyLabel
        case .sharpen(let field): field.historyLabel
        case .noiseReduction(let field): field.historyLabel
        case .detailBand(let field): field.historyLabel
        // Every other control's patch needs no companion number, so its patch names it.
        default: patch(0).historyLabel
        }
    }

    /// False for a control whose operation this build cannot render (Highlights and Shadows are
    /// available since S09b; ADR-096: the Defringe rows while Defringe is inert until R1).
    public var isAvailable: Bool {
        switch self {
        case .exposure: true
        case .tone(let field): field.isAvailable
        // Whether the photo's provider can apply it is a per-photo question
        // (`RawInspection.whiteBalanceSupport`), answered by Develop, not by the control.
        case .whiteBalance: true
        case .sharpen: true
        // S13: Luminance Detail, Color Detail and Color Smoothness have no method in this build.
        // Whether the photo's decoder can apply the others (Luminance: decoder 8 only) is a
        // per-photo question (`RawInspection.noiseReductionSupport`), answered by Develop.
        case .noiseReduction(let field): field.isAvailable
        case .detailBand: true
        case .dehaze: DehazeStatus.isAvailable
        case .presence, .mixer, .parametric: true
        case .grade: true
        case .vignette, .grain: true
        case .perspective: true
        case .lensScale, .lensManual: true
        // ADR-096: inert until R1 (`DefringeAvailability.isEnabled`): never shown, and a gesture is refused.
        case .defringe: GraphRegistry.isRendered(.defringe)
        }
    }

    /// True for a provider-stage control: a change re-decodes, and a drag is answered by the
    /// drag preview (`RenderInteraction.providerDrag`). S13: the noise reduction rows too.
    public var isProviderStage: Bool {
        switch self {
        case .whiteBalance, .noiseReduction: true
        // S17b: lens vignetting is a gain on the materialized surface (E-VIG route B, provisional);
        // under route A the vignetting rows would become provider-stage controls.
        case .exposure, .tone, .sharpen, .detailBand, .dehaze, .presence, .mixer, .parametric, .grade, .vignette, .grain, .perspective,
             .lensScale, .lensManual, .defringe: false
        }
    }

    /// The patch that sets this control to `value` (clamped to the control's range). S08: a
    /// white balance number needs the other number (`companion`: the value its row shows) to
    /// form the whole setting; the result is always `custom` (a manual change). A white balance
    /// patch without its companion is a programming error, never a silent 2000 K or tint 0
    /// (B1-A review item 5): it traps. ``SliderGestureTracker/begin`` refuses such a gesture first.
    /// S15: a grain patch made here offers no seed; a gesture uses ``patch(_:companion:variantID:)``, which does.
    /// S16b: a Transform row's patch carries the oriented source size when it is given, so the
    /// command can refit the crop (Constrain on) from the recipe alone. Develop always passes it;
    /// without it the crop is kept unchanged. (Rehearsal: S16b's `patch(_:source:)` is this
    /// function with `companion` left out.)
    public func patch(_ value: Int, companion: Int? = nil, source: GeometrySourceSize? = nil) -> EditPatch {
        switch self {
        case .exposure: return .setExposure(.clamping(hundredths: value))
        case .tone(let field): return .setTone(field, BasicToneValues.clamp(value))
        case .whiteBalance(let field):
            guard let companion else {
                preconditionFailure("a white balance patch needs the other number (its companion)")
            }
            return .setWhiteBalance(
                .clamping(
                    mode: .custom,
                    temperature: field == .temperature ? value : companion,
                    tint: field == .tint ? value : companion
                ),
                field == .temperature ? .temperature : .tint
            )
        case .sharpen(let field): return .setSharpen(field, SharpenValues.clamp(field, value))
        case .noiseReduction(let field): return .setNoiseReduction(field, NoiseReductionValues.clamp(value))
        case .detailBand(let field): return .setDetailBand(field, DetailBandValues.clamp(value))
        case .dehaze: return .setDehaze(DehazeValues.clamp(value))
        case .presence(let field): return .setPresence(field, PresenceValues.clamp(value))
        case .mixer(let field, let band): return .setMixer(field, band, ColorMixerValues.clamp(value))
        // The value is clamped against the head it is applied to (a split depends on its neighbors).
        case .parametric(let field): return .setParametric(field, value)
        // S12: a hue wraps around the circle; every other grading field is clamped.
        case .grade(let field): return .setGrade(field, field.normalized(value))
        case .vignette(let field): return .setVignette(field, VignetteValues.clamp(value, field))
        case .grain(let field): return .setGrain(field, GrainValues.clamp(value), seed: nil)
        case .perspective(let field): return .setPerspective(field, field.clamp(value), source: source)
        // S17b: a lens row's patch carries the source size too (a distortion change refits the crop
        // when Constrain is on).
        case .lensScale(let field):
            return .lens(.setScale(field, min(max(value, LensScaleField.range.lowerBound), LensScaleField.range.upperBound), source: source))
        case .lensManual(let field):
            return .lens(.setManual(field, min(max(value, field.range.lowerBound), field.range.upperBound), source: source))
        // S17d: the value is clamped to the row's range here and to the colour's other hue endpoint
        // against the head it is applied to (`DefringeValues.with(_:_:)`).
        case .defringe(let field):
            return .lens(.setDefringe(field, min(max(value, field.range.lowerBound), field.range.upperBound)))
        }
    }

    /// True for a control whose patch needs a companion number (the white balance rows).
    public var needsCompanion: Bool {
        if case .whiteBalance = self { return true }
        return false
    }

    /// The control's value in a recipe.
    public func value(in recipe: DevelopRecipe) -> Int {
        switch self {
        case .exposure: recipe.exposure.hundredths
        case .tone(let field): recipe.basicTone[field]
        // As Shot has no number in the recipe (the row shows the As-Shot read-back instead): 0.
        case .whiteBalance(let field): (field == .temperature ? recipe.whiteBalance.temperature : recipe.whiteBalance.tint) ?? 0
        case .sharpen(let field): recipe.sharpen[field]
        case .noiseReduction(let field): recipe.noiseReduction[field]
        case .detailBand(let field): recipe.detailBand[field]
        case .dehaze: recipe.dehaze.amount
        case .presence(let field): recipe.presence[field]
        case .mixer(let field, let band): recipe.colorMixer[field, band]
        case .parametric(let field): recipe.toneCurve.parametric[field]
        case .grade(let field): recipe.colorGrade[field]
        case .vignette(let field): recipe.postCropVignette[field]
        case .grain(let field): recipe.grain[field]
        case .perspective(let field): recipe.perspective[field]
        case .lensScale(let field): recipe.lensProfile.scales[field]
        case .lensManual(let field): recipe.lensManual[field]
        case .defringe(let field): recipe.defringe[field]
        }
    }

    /// Which SDR clipping map the row shows while Option is held (document 28; operator sheet
    /// section 4): Exposure and Whites (and Highlights) show highlights, Blacks (and Shadows)
    /// shadows, Contrast none.
    public var clippingDiagnostic: ClippingDiagnostic? {
        switch self {
        case .exposure, .tone(.whites), .tone(.highlights): .highlight
        case .tone(.blacks), .tone(.shadows): .shadow
        // Document 28 lists no Option view for white balance (operator sheet 1.2: never invent one).
        case .tone(.contrast), .whiteBalance: nil
        // S13: the sharpening rows have their own views (`sharpenDiagnostic`), never a clipping
        // map; the noise reduction rows have none (operator sheet 4.3).
        case .sharpen, .noiseReduction: nil
        // S14: Texture and Clarity have no Option view (document 28: never invent one; operator sheet 5.1).
        case .detailBand: nil
        // ADR-130: document 28 defines no Option view for Dehaze (never invent one).
        case .dehaze: nil
        // S10: document 28 defines no view for Presence or the color mixer (operator sheet 0.12).
        case .presence, .mixer: nil
        // S11: no view for the curve rows either (operator sheet 0.12).
        case .parametric: nil
        // S12: document 28 defines no view for the color grading rows (operator sheet 0.12).
        case .grade: nil
        // S15: none for the vignette or grain either (operator sheets 6.1, 6.2: "Diagnostic: None").
        case .vignette, .grain: nil
        // S16b: no Option map for the Transform rows (document 28: never invent one).
        case .perspective: nil
        // S17b: none for the lens rows either (a grid overlay shows while dragging; presentation only).
        case .lensScale, .lensManual: nil
        // S17d: the Defringe rows have their own view (`defringeDiagnostic`), never a clipping map.
        case .defringe: nil
        }
    }

    /// S13 (document 28 DIAG-02): the sharpening view a row shows while Option is held: Amount
    /// the monochrome result, Radius and Detail the response, Masking the eligibility.
    public var sharpenDiagnostic: SharpenDiagnosticView? {
        if case .sharpen(let field) = self { return field.diagnosticView }
        return nil
    }

    /// S17d (document 28: "purple/green defringe amount and hue endpoints"): the Defringe view a
    /// row shows while Option is held: the selection field of the row's own colour.
    public var defringeDiagnostic: DefringeDiagnosticView? {
        if case .defringe(let field) = self { return DefringeDiagnosticView(field.color) }
        return nil
    }

    /// True for a row with an Option view of any kind.
    public var hasDiagnostic: Bool { clippingDiagnostic != nil || sharpenDiagnostic != nil || defringeDiagnostic != nil }

    /// The controls of the Basic panel in display order.
    public static let basicPanel: [DevelopControl] = [DevelopControl.exposure] + ToneField.displayOrder.map { DevelopControl.tone($0) }
    /// S08: the white balance rows, above Exposure (document 33): Temperature, then Tint.
    public static let whiteBalancePanel: [DevelopControl] = WhiteBalanceField.allCases.map { DevelopControl.whiteBalance($0) }
    /// S13: the Detail panel's rows in display order: Sharpening (Amount, Radius, Detail, Masking),
    /// then Noise Reduction (Luminance, Detail, Contrast, Color, Detail, Smoothness).
    public static let sharpenRows: [DevelopControl] = SharpenField.displayOrder.map { DevelopControl.sharpen($0) }
    public static let noiseReductionRows: [DevelopControl] = NoiseReductionField.displayOrder.map { DevelopControl.noiseReduction($0) }
    public static let detailPanel: [DevelopControl] = sharpenRows + noiseReductionRows
    /// S14: the Presence rows this build can edit, in Lightroom's order (Texture, Clarity; then
    /// Dehaze, ``dehazeRows``, then Vibrance and Saturation).
    /// Rehearsal: renamed from `presenceRows` (S10's `presenceRows` are Vibrance and Saturation).
    public static let detailBandRows: [DevelopControl] = DetailBandField.displayOrder.map { DevelopControl.detailBand($0) }
    /// ADR-130: the Dehaze row, after Clarity (Lightroom's Presence order: Texture, Clarity, Dehaze,
    /// Vibrance, Saturation).
    public static let dehazeRows: [DevelopControl] = [.dehaze]

    /// S17b: the Lens Corrections panel's rows: the profile amounts Lightroom shows (Distortion,
    /// Vignetting; the CA amount has no slider in Lightroom and none here), then the Manual tab.
    public static let lensProfileRows: [DevelopControl] = [.lensScale(.distortion), .lensScale(.vignetting)]
    public static let lensManualRows: [DevelopControl] = LensManualField.allCases.map { DevelopControl.lensManual($0) }
    /// S17d: the Defringe rows of the Manual tab: Purple (Amount, Hue Lo, Hue Hi), then Green (the declared
    /// controls; what Develop shows is ``shownDefringeRows``).
    public static let defringeRows: [DevelopControl] = DefringeField.displayOrder.map { DevelopControl.defringe($0) }
    /// ADR-096: the Defringe rows Develop shows: none while Defringe is inert (until R1), else ``defringeRows``.
    public static var shownDefringeRows: [DevelopControl] { GraphRegistry.isRendered(.defringe) ? defringeRows : [] }

    /// S16b: the controls of the Transform panel in display order.
    public static let transformPanel: [DevelopControl] = PerspectiveField.displayOrder.map { DevelopControl.perspective($0) }
}

/// The final intent of one slider gesture (one history step per gesture; document 33).
/// Modifier-only changes and gestures that end on their starting value produce none.
public struct SliderEditIntent: Sendable, Hashable {
    public let variantID: VariantID
    /// The head revision the gesture started from (informational; the command's base is the
    /// predicted head when it is computed).
    public let baseHeadRevisionID: RevisionID
    public let gestureID: GestureID
    public let kind: EditGestureKind
    public let control: DevelopControl
    public let before: Int
    public let after: Int
    /// S08: the other white balance number during the gesture (nil for every other control).
    public let companion: Int?

    public init(variantID: VariantID, baseHeadRevisionID: RevisionID, gestureID: GestureID, kind: EditGestureKind,
                control: DevelopControl, before: Int, after: Int, companion: Int? = nil) {
        self.variantID = variantID
        self.baseHeadRevisionID = baseHeadRevisionID
        self.gestureID = gestureID
        self.kind = kind
        self.control = control
        self.before = before
        self.after = after
        self.companion = companion
    }

    /// The patch the durable command path receives (S08: with the companion number; S15: a grain patch
    /// carries the variant's seed).
    public var patch: EditPatch { patch(source: nil) }

    /// ``patch`` with the oriented source size for the rows that refit the crop (S16b). Develop commits
    /// through this one, so the companion and the grain seed are never lost (lease 12).
    public func patch(source: GeometrySourceSize?) -> EditPatch {
        control.patch(after, companion: companion, variantID: variantID, source: source)
    }
}

/// One slider gesture at a time, on any Develop control (the generalization of S04/S05's
/// ``ExposureGestureTracker``; S09 brief section 3; documents 26/28/33): pointer-down (or the
/// first key step, a text entry, or a reset) begins it with its `before` value; each change
/// updates the transient value; mouse-up, 500 ms of key idle, focus loss or a photo/workspace
/// switch ends it with one intent (none when the value did not change); Escape cancels it and
/// restores `before`. Beginning a gesture on another row ends the live one first (with its
/// intent). Modifier changes never begin, end or change a gesture.
public struct SliderGestureTracker: Sendable, Hashable {
    public struct Gesture: Sendable, Hashable {
        public let id: GestureID
        public let kind: EditGestureKind
        public let variantID: VariantID
        public let baseHeadRevisionID: RevisionID
        public let control: DevelopControl
        public let before: Int
        public fileprivate(set) var current: Int
        /// Transient updates within the gesture (value log length).
        public fileprivate(set) var updates: Int
        /// S08: the other white balance number, fixed for the gesture (nil for other controls).
        public let companion: Int?

        /// The patch of the gesture's current value (the transient recipe and the checkpoint).
        public var patch: EditPatch { patch(source: nil) }

        /// ``patch`` with the oriented source size (S16b), as ``SliderEditIntent/patch(source:)``.
        public func patch(source: GeometrySourceSize?) -> EditPatch {
            control.patch(current, companion: companion, variantID: variantID, source: source)
        }
    }

    public private(set) var active: Gesture?

    public init() {}

    /// Begins a gesture. The caller ends an existing gesture first; a stray one is ended
    /// here and its intent returned in `ended`.
    public mutating func begin(
        kind: EditGestureKind, variantID: VariantID, baseHeadRevisionID: RevisionID, control: DevelopControl, value: Int,
        companion: Int? = nil
    ) -> (gesture: Gesture, ended: SliderEditIntent?) {
        // B1-A review item 5: a white balance gesture without the other number would write a made-up setting.
        precondition(!control.needsCompanion || companion != nil, "a white balance gesture needs its companion number")
        let ended = end()
        let gesture = Gesture(id: GestureID(), kind: kind, variantID: variantID, baseHeadRevisionID: baseHeadRevisionID,
                              control: control, before: value, current: value, updates: 0, companion: companion)
        active = gesture
        return (gesture, ended)
    }

    /// The transient value changed (renders immediately; no intent yet).
    public mutating func update(_ value: Int) {
        guard var gesture = active else { return }
        gesture.current = value
        gesture.updates += 1
        active = gesture
    }

    /// Ends the gesture: one intent when the value changed, else nil.
    public mutating func end() -> SliderEditIntent? {
        guard let gesture = active else { return nil }
        active = nil
        guard gesture.current != gesture.before else { return nil }
        return SliderEditIntent(
            variantID: gesture.variantID, baseHeadRevisionID: gesture.baseHeadRevisionID, gestureID: gesture.id,
            kind: gesture.kind, control: gesture.control, before: gesture.before, after: gesture.current, companion: gesture.companion
        )
    }

    /// Escape: the gesture is abandoned; its control and starting value are returned (no intent).
    public mutating func cancel() -> (control: DevelopControl, before: Int)? {
        guard let gesture = active else { return nil }
        active = nil
        return (gesture.control, gesture.before)
    }
}
