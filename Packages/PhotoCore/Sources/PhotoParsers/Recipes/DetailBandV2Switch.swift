/// **The detailBand v2 switch** (orchestrator 2026-11-15, as ADR-140's `ToneProcessV3` switch; reversible).
///
/// OP-DETAIL-BAND-2 (`detailBand` version 2, the local-Laplacian pyramid of ADR-095) is merged into main as an
/// **internal** operator: Dehaze's ADR-130 detail term calls `DetailBandPyramidOperator` directly. Whether Clarity and
/// Texture may record or render version 2 is ADR-120's decision (the v3d lane's held-out read), not this merge's.
///
/// While the switch is **off** (the default):
/// - a recipe whose `detailBand` operation records version 2 is an **unsupported version**, exactly as before the merge
///   (``RecipeDecoder/parsedOperationVersions``); nothing writes version 2 (new values record version 1, ADR-134, and no
///   Update-to-Current-Process step exists);
/// - the user-facing Clarity and Texture are OP-DETAIL-BAND-1 everywhere, and the capability set, the preset map and the
///   XMP export are unchanged.
///
/// Turning it on makes recorded version-2 values decode and render (the merged lane's behaviour). It lives in PhotoParsers
/// because the decoder is the lowest layer that decides which recorded versions exist; every other layer reads it from
/// here (the independent verifier mirrors it in `catalog_history_checks.py`, checked by a test).
public enum DetailBandV2Switch {
    public static let isEnabled = false
    /// The recorded `detailBand` versions a recipe may carry.
    public static var recipeVersions: Set<Int64> { isEnabled ? [1, 2] : [1] }
}
