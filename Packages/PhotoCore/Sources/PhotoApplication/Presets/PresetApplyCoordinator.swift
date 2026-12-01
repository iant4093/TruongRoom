import Foundation
import PhotoContracts
import PhotoDomain

/// What a click on a preset does for one photo (S22 brief section 7; document 32: "default Apply
/// is blocked … offer an explicitly named 'Apply supported settings only' … don't label the
/// preset fully compatible afterward").
public enum PresetApplyDecision: Sendable, Hashable {
    /// A fully supported preset: apply every setting.
    case apply(PresetApplication)
    /// A partial or adaptive preset with something this build can apply: the user must choose
    /// "Apply supported settings only" after seeing what is left out.
    case confirmSupportedOnly(PresetApplication)
    /// The supported settings equal the photo's current values: no command, no history step.
    case unchanged(String)
    /// Nothing can be applied (the reason is shown; the report sheet lists every field).
    case blocked(String)
}

/// Applies a develop preset to the active photo through the durable command path (S05): one
/// `develop.applyPreset` command, one new revision, one history step ("Preset: Name"), undone by
/// ⌘Z like any other step. The intent names the preset version by the SHA-256 of its imported
/// bytes, the capability hash and the applied table rows; the recipe gains no preset field.
///
/// Only the preset's *supported* settings are in the delta. Deferred settings ("operator not
/// available in this build") are listed in the report and never applied, guessed or dropped
/// silently.
public enum PresetApplyCoordinator {
    /// The decision for one preset, its capability report for this photo, and the photo's
    /// predicted head recipe.
    ///
    /// `variantID` names the photo: grain a preset turns on takes that photo's own seed (S15 rule,
    /// recorded in the intent's delta). Without it grain keeps a seed the photo already has and is
    /// otherwise left untouched.
    ///
    /// `frame` (E-LRP batch 2, crs-map/7) is the photo's size and orientation: with it a preset's crop corners and
    /// Transform fields are Lightroom's sensor-frame numbers, as Lightroom applies them on a turned photo; it is
    /// recorded in the intent. Without it they are applied in the displayed frame (crs-map/6).
    public static func decide(
        preset: PresetRecord, report: PresetCompatibilityReport, base: DevelopRecipe, variantID: VariantID? = nil,
        frame: PresetApplyFrame? = nil
    ) -> PresetApplyDecision {
        if let reason = report.applyBlockedReason { return .blocked(reason) }
        guard let version = preset.currentVersion else { return .blocked("This preset has no current version") }
        let mode: PresetApplyMode = report.canApplyFully ? .full : .supportedOnly
        guard report.canApplyFully || report.canApplySupportedOnly else {
            return .blocked("No setting of this preset can be applied in this build")
        }
        let delta = report.delta.seeded(variantID.map(GrainSeed.newOperation(for:)))
        guard delta.applied(to: base, geometrySource: frame?.geometrySource) != base else {
            return .unchanged("This photo already has this preset's supported settings; nothing was changed")
        }
        let application = PresetApplication(
            presetID: preset.presetID, versionID: version.versionID, sourceHash: version.sourceHash, capabilityHash: report.capabilityHash,
            tableVersion: report.tableVersion, mode: mode, name: preset.name, appliedRowIDs: report.appliedRowIDs, delta: delta,
            frame: frame
        )
        return mode == .full ? .apply(application) : .confirmSupportedOnly(application)
    }

    /// Submits the application as one command on the variant's predicted head. Nil when the
    /// durable path refuses it (a save failure outstanding, a full queue, an unresolved decoder
    /// pin); nothing changed then. A preset click has no drag and no checkpoint: its gesture ID
    /// is fresh and its kind is `preset`.
    /// S23c (B1-J INDEX item 117, C3): `lightroomProxy` marks a click on a Lightroom Smart Preview
    /// proxy (no pin, explicitly), as Develop's other gestures on it are.
    @MainActor
    public static func submit(
        _ application: PresetApplication, to variantID: VariantID, pin: DecoderPin?, lightroomProxy: Bool = false,
        through edits: any DurableEditService
    ) -> CommandTicket? {
        let gesture = lightroomProxy
            ? GestureReference.unpinnedLightroomProxy(gestureID: GestureID(), kind: .preset)
            : GestureReference(gestureID: GestureID(), kind: .preset, pin: pin)
        return edits.submit(.applyPreset(application), to: variantID, gesture: gesture)
    }
}
