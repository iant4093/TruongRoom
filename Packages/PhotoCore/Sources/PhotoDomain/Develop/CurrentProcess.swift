import Foundation

/// ADR-100.1: process versions, like Lightroom's. A photo keeps its recorded process and renders bit-identically
/// until the user chooses **Photo ▸ Develop Settings ▸ Update to Current Process** (per photo or for the selection,
/// one undoable step each, "Update to Current Process"). This type is that command's single entry point: it lists a
/// recipe's pending steps and brings the recipe to the current process. Each step is one case of
/// ``ProcessUpdateStep``; ADR-100's graph v4 adds its own case here, beside ADR-101's, ADR-103's, ADR-131's, ADR-140's and ADR-144's.
public enum ProcessUpdateStep: String, Sendable, Hashable, CaseIterable, Codable {
    /// ADR-101: the recipe's built-in lens correction resolved by the current ``EmbeddedLensPolicy`` (nothing
    /// recorded, or an older policy). Needs the original's in-file facts (``ProcessUpdateInputs/embeddedLens``).
    case embeddedLensPolicy
    /// ADR-103: a stored grain operation at the current grain version (4; ADR-144 with ``ProcessBump2/isEnabled``: 5, from
    /// version 1 and from version 4) with the fixed seed (``GrainSeed/lightroomLike``), its Amount, Size and Roughness
    /// kept. Needs no input.
    case grainVersion
    /// ADR-131 (OP-CA-AUTO-1 v2): a stored `caAuto` at version 1 moves to version 2 with its switch kept and its v1
    /// estimate dropped, so the photo is estimated again by the v2 estimator. Needs no input.
    case caAutoVersion
    /// ADR-140: a stored post-crop vignette at the current version (2, VG-1), every slider and the style kept. Needs no
    /// input. Pending only while ``ToneProcessV3/isEnabled`` (otherwise version 1 is current).
    case vignetteVersion
    /// ADR-140: a stored tone curve at the current version (2, V5-PC point curves), every knot and parametric value
    /// kept. Needs no input. Pending only while ``ToneProcessV3/isEnabled``.
    case toneCurveVersion
    /// ADR-144: a stored `presence` at the current version (2, vibrance v2), Saturation and Vibrance kept. Needs no input.
    /// Pending only while ``ProcessBump2/isEnabled`` (otherwise version 1 is current).
    case presenceVersion
    /// ADR-144: a stored `basicTone` at the current version (2, T10 Whites/Blacks), all five fields kept. Needs no input.
    /// Pending only while ``ProcessBump2/isEnabled``.
    case basicToneVersion

    /// Whether the step needs facts read from the photo's original (``ProcessUpdateInputs``).
    public var needsSourceFacts: Bool {
        switch self {
        case .embeddedLensPolicy: true
        case .grainVersion, .caAutoVersion, .vignetteVersion, .toneCurveVersion, .presenceVersion, .basicToneVersion: false
        }
    }
}

/// The per-photo facts a step needs, read from the photo's original by the caller (never inside this pure type).
public struct ProcessUpdateInputs: Sendable, Hashable {
    /// ADR-101: the original's make, model and in-file lens facts (Lightroom's lens profile name is not an input here:
    /// an update resolves from the file).
    public var embeddedLens: EmbeddedLensPolicy.Input?

    public init(embeddedLens: EmbeddedLensPolicy.Input? = nil) {
        self.embeddedLens = embeddedLens
    }
}

public enum CurrentProcess {
    /// The menu command and each photo's history step, as Lightroom names them.
    public static let historyLabel = "Update to Current Process"
    /// The row recorded in the batch value (`batches.value.items`): the process as a whole, not a settings row.
    public static let settingsItem = SettingsItemID("process.current")
    /// The current process as one token (the batch's source provider): every step's current version. ADR-140's two
    /// operations join it only with ``ToneProcessV3/isEnabled`` (while it is off the token is unchanged); ADR-144's two
    /// only with ``ProcessBump2/isEnabled`` (`grain5` follows from the grain version):
    /// `process/embeddedLens2/grain5/caAuto2/vignette2/toneCurve2/presence2/basicTone2` with both switches on.
    public static var identifier: String {
        var token = "process/embeddedLens\(EmbeddedLensPolicy.currentVersion)/grain\(GrainValues.algorithmVersion)/caAuto\(CAAutoValues.algorithmVersion)"
        if ToneProcessV3.isEnabled {
            token += "/vignette\(VignetteValues.algorithmVersion)/toneCurve\(ToneCurveValues.algorithmVersion)"
        }
        if ProcessBump2.isEnabled {
            token += "/presence\(PresenceValues.algorithmVersion)/basicTone\(BasicToneValues.algorithmVersion)"
        }
        return token
    }

    /// The steps that would change `recipe`, in order (empty: it is at the current process).
    public static func pendingSteps(_ recipe: DevelopRecipe) -> [ProcessUpdateStep] {
        var steps: [ProcessUpdateStep] = []
        if recipe.needsEmbeddedLensPolicyUpdate { steps.append(.embeddedLensPolicy) }
        if recipe.grain.needsProcessUpdate { steps.append(.grainVersion) }
        if recipe.caAuto.needsProcessUpdate { steps.append(.caAutoVersion) }
        if recipe.postCropVignette.needsProcessUpdate { steps.append(.vignetteVersion) }
        if recipe.toneCurve.needsProcessUpdate { steps.append(.toneCurveVersion) }
        if recipe.presence.needsProcessUpdate { steps.append(.presenceVersion) }
        if recipe.basicTone.needsProcessUpdate { steps.append(.basicToneVersion) }
        return steps
    }

    public static func needsUpdate(_ recipe: DevelopRecipe) -> Bool { !pendingSteps(recipe).isEmpty }

    public enum Outcome: Sendable, Hashable {
        /// The recipe at the current process (every pending step applied; the operations' values are kept).
        case updated(DevelopRecipe)
        /// Nothing to do.
        case current
        /// A pending step needs an input the caller did not have.
        case missingInput(ProcessUpdateStep)
    }

    /// `recipe` brought to the current process with the photo's `inputs`.
    public static func update(_ recipe: DevelopRecipe, inputs: ProcessUpdateInputs) -> Outcome {
        let steps = pendingSteps(recipe)
        guard !steps.isEmpty else { return .current }
        var updated = recipe
        for step in steps {
            switch step {
            case .embeddedLensPolicy:
                guard let input = inputs.embeddedLens else { return .missingInput(step) }
                updated = updated.with(builtInLensCorrection: EmbeddedLensPolicy.resolve(input).recorded)
            case .grainVersion:
                updated = updated.with(grain: updated.grain.atCurrentProcess)
            case .caAutoVersion:
                updated = updated.with(caAuto: updated.caAuto.atCurrentProcess)
            case .vignetteVersion:
                updated = updated.with(postCropVignette: updated.postCropVignette.atCurrentProcess)
            case .toneCurveVersion:
                updated = updated.with(toneCurve: updated.toneCurve.atCurrentProcess)
            case .presenceVersion:
                updated = updated.with(presence: updated.presence.atCurrentProcess)
            case .basicToneVersion:
                updated = updated.with(basicTone: updated.basicTone.atCurrentProcess)
            }
        }
        return updated == recipe ? .current : .updated(updated)
    }
}
