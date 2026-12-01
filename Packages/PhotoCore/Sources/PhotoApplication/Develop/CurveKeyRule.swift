/// The arrow keys of the tone-curve editor and the parametric split bar (ADR-085.6, amended by
/// ADR-098 results item 5), pure and main-actor-free so they are tested without a window.
///
/// Lightroom Classic (observed 2026-10-17 on the user's Lightroom installation): with a curve point
/// selected, **↑/↓ nudge its Output by 1** on the 0…255 scale, and **←/→ change the photo**. So a
/// focused curve control keeps only ↑, ↓ and Escape, and only while a point (or a split) is selected
/// and drawn as selected; ← and → always go to Develop's photo navigation (ADR-085.1).
///
/// Not observed, labelled unverified: Shift+↑/↓ nudges a point by 5 (the earlier step, kept), and the
/// split bar (Lightroom has no keyboard path to it that was observed) moves the selected split with
/// ↑ (right) and ↓ (left) by the region rows' step, so it keeps a keyboard path without ←/→.
public enum CurveKeyRule {
    public static let leftArrow: UInt16 = 123
    public static let rightArrow: UInt16 = 124
    public static let downArrow: UInt16 = 125
    public static let upArrow: UInt16 = 126
    public static let escape: UInt16 = 53

    /// One ↑/↓ press moves the selected point's Output by this much (0…255 scale; observed).
    public static let pointNudge = 1
    /// Shift+↑/↓ (not observed in Lightroom; the earlier step kept, unverified).
    public static let largePointNudge = 5

    /// True when a focused curve editor or split bar keeps the key instead of Develop's routing: ↑, ↓
    /// and Escape, and only while a point or split is selected. ← and → are never kept: they change
    /// the photo even with a point selected.
    public static func controlKeepsKey(keyCode: UInt16, hasSelection: Bool) -> Bool {
        hasSelection && [upArrow, downArrow, escape].contains(keyCode)
    }

    /// The Output change of one key press on the selected point: ↑ +1, ↓ −1 (Shift ±5); nil for any
    /// other key (← and → included, which move nothing).
    public static func pointNudge(keyCode: UInt16, shift: Bool) -> Int? {
        let step = shift ? largePointNudge : pointNudge
        switch keyCode {
        case upArrow: return step
        case downArrow: return -step
        default: return nil
        }
    }

    /// The direction one key press moves the selected split: ↑ +1 (right), ↓ −1 (left); nil for any
    /// other key (← and → included).
    public static func splitDirection(keyCode: UInt16) -> Int? {
        switch keyCode {
        case upArrow: return 1
        case downArrow: return -1
        default: return nil
        }
    }
}
