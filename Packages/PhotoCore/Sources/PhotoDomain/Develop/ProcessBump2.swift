import Foundation

/// **The one switch of ADR-144** (graph-v3 process bump 2: `presence` version 2 = vibrance v2 (VP-b⁺),
/// `basicTone` version 2 = T10 Whites/Blacks, `grain` version 5 = G12; ADR-144 item 1). Independent of
/// ``ToneProcessV3`` (both are on in the shipped state). When it is on (packet P5 of the ADR-144 plan), it gates:
/// - ``PresenceValues`` and ``BasicToneValues``: `algorithmVersion` 2 (else 1) and version 2 in `renderableVersions`
///   ([1, 2], else [1]);
/// - ``GrainValues``: `algorithmVersion` 5 (else 4) and version 5 in `renderableVersions` ([1, 4, 5], else [1, 4]);
/// - ``CurrentProcess``: the `presenceVersion` and `basicToneVersion` steps, and `grainVersion` targeting 5 (from 1 and
///   4); the identifier gains `/presence2/basicTone2` (and `grain4` becomes `grain5`);
/// - the XMP field map `crs-map/14` (FT-038…042 → basicTone v2, FT-047/048 → presence v2, FT-148…150 → grain v5) and
///   ``DevelopCapabilitySet/renderedVersions``, so the capability hash changes exactly once, here.
///
/// While it is off (the state before P5, and the reversal state) nothing changes for any user path: algorithm versions stay
/// 1 / 1 / 4, recipe bytes and the capability hash are unchanged. P0 (scaffold) added the switch; packet P1 (versioning)
/// reads it in the places listed above (the parser reads version 2 / 5 in every state; the codec refuses what the switch
/// does not render). Reversal: setting ``shipped`` back to `false` makes new operations record the old versions again; stored
/// version-2/5 operations stay decodable and renderable.
public enum ProcessBump2 {
    /// The value this build ships: `true` since packet P5 (ADR-144 integration, 2026-11-23), after preview, the fit
    /// refinement and export render the new versions (packets P2, P3/P3b and P4/P4b).
    public static let shipped = true
    /// Whether the new versions exist: ``shipped``, unless a test runs inside ``testOverride``.
    public static var isEnabled: Bool { testOverride ?? shipped }
    /// Tests only: `ProcessBump2.$testOverride.withValue(true) { … }` exercises the switched-on paths within that task
    /// (a task-local value, so parallel tests do not see it). Never set by product code. Values cached in a `static let`
    /// elsewhere (the capability set, the field map's rows) are not recomputed by it; tests of those read the shipped state.
    @_spi(Testing) @TaskLocal public static var testOverride: Bool?
}
