import Foundation

/// **The one switch of ADR-140** (graph-v3 process bump 1: `postCropVignette` version 2 = VG-1 in the scene stage,
/// `toneCurve` version 2 = V5-PC; ADR-120 items 5 and 9). Like ``DefringeAvailability``, every path reads it through
/// the values types, so flipping it is the only change that turns version 2 on:
/// - ``VignetteValues/algorithmVersion`` and ``ToneCurveValues/algorithmVersion`` are 2 (else 1): the version an edit
///   that **creates** the operation records, and the version sidecar, preset and Lightroom-catalog imports record;
/// - version 2 is in their `renderableVersions` (else a stored version 2 is unsupported: decoded, refused, never written);
/// - ``CurrentProcess`` gains the `vignetteVersion` and `toneCurveVersion` steps (a stored version 1 needs the update);
/// - the XMP field map is `crs-map/13` and its vignette and curve rows import at version 2, and
///   ``DevelopCapabilitySet/renderedVersions`` names version 2, so the capability hash changes exactly once, here.
///
/// While it is off (packets P1–P4 of the plan merged, P5 not yet) nothing changes for any user path: algorithm
/// versions stay 1, recipe bytes and the capability hash are unchanged. P5 sets it to `true` last, after preview and
/// export render version 2. Reversal (ADR-140 item 9): setting it back to `false` makes new operations record version 1
/// again. `whiteBalance` version 2 (V6-W, ADR-120 item 10) is a separate packet and is not governed by this switch yet.
public enum ToneProcessV3 {
    /// The value this build ships: `true` since packet P5 (ADR-140 integration, 2026-11-15), after preview, the fit
    /// refinement and export render version 2 (packets P3a/P3b/P3c/P4).
    public static let shipped = true
    /// Whether version 2 exists: ``shipped``, unless a test runs inside ``testOverride``.
    public static var isEnabled: Bool { testOverride ?? shipped }
    /// Tests only: `ToneProcessV3.$testOverride.withValue(true) { … }` exercises the switched-on paths within that task
    /// (a task-local value, so parallel tests do not see it). Never set by product code. Values cached in a `static let`
    /// elsewhere (the capability set, the field map's rows) are not recomputed by it; tests of those read the shipped state.
    @_spi(Testing) @TaskLocal public static var testOverride: Bool?
}
