/// The Shift steps of Develop's selected slider row (`+`/`=` and `-` with Shift; ADR-085 item 2),
/// as Lightroom Classic does them (ADR-098 results item 1; observed 2026-10-17 on the user's
/// **modified** Lightroom Classic 15.5 installation, a private observation log row 2):
///
/// | Row | plain | Shift | Source |
/// |---|---|---|---|
/// | Exposure | 0.10 EV | 0.33 EV | observed |
/// | Contrast (and every −100…+100 / 0…100 row with a step of 5) | 5 | 20 | observed (Contrast; Clarity plain 5) |
/// | Temperature | 2 mired (≈ 50 K at 5000 K) | four such steps (≈ 200 K at 5000 K) | observed 50 / 200 K |
/// | Tint | 5 | 20 | observed |
///
/// Rows Lightroom was not observed on follow the same pattern (labelled unverified): a row whose
/// plain step is 5 units (or 5°) takes 4× with Shift; any other row keeps its documented ratio
/// (Sharpening Radius 0.5 / 1.0 px). ↑/↓ never step a slider and ←/→ always change the photo.
public enum SliderKeySteps {
    /// Shift multiplies the plain step of a 5-unit row by 4 (Lightroom: Contrast 5 → 20, Tint 5 → 20).
    public static let shiftMultiplier = 4

    /// The Shift step of a row whose plain step is `step` units (a 5-unit row: 20).
    public static func large(_ step: Int) -> Int { shiftMultiplier * step }

    /// Exposure, in hundredths of an EV: plain 0.10 EV, Shift 0.33 EV (observed).
    public static let exposureStepHundredths = 10
    public static let exposureLargeStepHundredths = 33

    /// Temperature: Shift takes this many plain 2-mired steps (``WhiteBalanceScale/keyMiredStep``):
    /// ≈ 200 K at 5000 K, Lightroom's observed 200 K. Away from about 5000 K Lightroom's step was not
    /// observed (unverified).
    public static let temperatureLargeStepCount = 4

    /// Sharpening Radius, in tenths of a pixel: plain 0.5 px, Shift 1.0 px (the documented 2× ratio,
    /// not observed in Lightroom; unverified). Its whole range is 2.5 px.
    public static let sharpenRadiusLargeStepTenths = 10
}
