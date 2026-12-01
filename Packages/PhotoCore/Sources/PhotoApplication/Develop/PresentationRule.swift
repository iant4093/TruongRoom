import Foundation
import PhotoDomain

/// Why a finished frame is not shown (it may still have filled a cache under its own key).
public enum FrameRejection: String, Sendable, Hashable, CaseIterable {
    case wrongVariant
    case staleGeneration
    case wrongRecipe
    case wrongDiagnostic
    case wrongDisplaySpace
    /// A lower quality never replaces a higher one of the same identity.
    case lowerQuality
    /// S09: a render with (or without) the persistent clipping indicators while the state is the
    /// other way round. Placeholders carry none and are shown either way.
    case wrongClipIndicators
    /// S09b: a frame of a coarser fit tier (the fast fit-scale render) never replaces a finer one
    /// (the refined frame) of the same state.
    case lowerTier
    /// S20d: a Before frame for an After presenter, or the reverse (placeholders too).
    case wrongRole
}

public enum PresentationDecision: Sendable, Hashable {
    case present
    case reject(FrameRejection)
}

/// The presenter's exact-match rule (document 26; S04 brief 4.2, D4-8): a frame replaces
/// what is on screen only when its variant, presentation generation, recipe, diagnostic and
/// display space equal the current state, and its quality is at least that of an on-screen
/// frame of the same identity. Anything else is rejected, never "close enough".
///
/// Placeholder frames (embedded camera preview, cached preview) are not renders of the
/// recipe: they carry no recipe hash, may show while nothing better of the same photo and
/// generation is on screen, and never replace a render.
///
/// S08: a drag-preview frame (`approximation` other than `.none`) renders the current recipe at
/// a reduced resolution. It is shown like a render of its recipe, but never replaces an exact
/// frame of the same state (`lowerQuality`), and the exact frame always replaces it.
///
/// S09b (ADR-063 item 1): fit-view frames also carry a tier (`fast`, `fit2x`, `full`). A frame of
/// a coarser tier never replaces a finer frame of the same state and quality (`lowerTier`): a fast
/// frame that finishes after the refined frame of the same recipe and view arrived is dropped.
/// The view size and zoom are part of the presentation generation, so "the same state" is the
/// same view. A finer or equal tier replaces what is shown; another recipe, diagnostic or
/// clipping-indicator state is another state and is decided by the rules above.
///
/// S20d: the role comes first. A Before frame (Develop's before/after) is never shown by an After
/// presenter and the reverse, even when variant, generation and recipe happen to match (a Before
/// of an unedited photo has the After's recipe hash).
public enum PresentationRule {
    public static func decide(
        _ frame: FrameIdentity, current: PresentationState, onScreen: FrameIdentity?,
        tier: RenderTier = .fast, onScreenTier: RenderTier = .fast
    ) -> PresentationDecision {
        guard frame.role == current.role else { return .reject(.wrongRole) }
        guard frame.variantID == current.variantID else { return .reject(.wrongVariant) }
        guard frame.generation == current.generation else { return .reject(.staleGeneration) }
        guard frame.diagnostic == current.diagnostic else { return .reject(.wrongDiagnostic) }
        guard frame.displaySpaceID == current.displaySpaceID else { return .reject(.wrongDisplaySpace) }
        if frame.quality.isPlaceholder {
            if let onScreen, onScreen.variantID == frame.variantID, onScreen.generation == frame.generation,
               onScreen.diagnostic == frame.diagnostic, onScreen.displaySpaceID == frame.displaySpaceID,
               onScreen.quality >= frame.quality {
                return .reject(.lowerQuality)
            }
            return .present
        }
        guard frame.recipeHash == current.recipeHash else { return .reject(.wrongRecipe) }
        guard frame.clipIndicators == current.clipIndicators else { return .reject(.wrongClipIndicators) }
        if let onScreen, onScreen.matches(current), onScreen.quality > frame.quality {
            return .reject(.lowerQuality)
        }
        if let onScreen, onScreen.matches(current), onScreen.quality == frame.quality, onScreen.approximation == .none,
           frame.approximation != .none {
            return .reject(.lowerQuality)
        }
        if let onScreen, onScreen.matches(current), onScreen.quality == frame.quality, onScreenTier > tier {
            return .reject(.lowerTier)
        }
        return .present
    }
}
