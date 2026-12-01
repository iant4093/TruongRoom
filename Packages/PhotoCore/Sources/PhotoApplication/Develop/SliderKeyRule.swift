/// The keys that step Develop's selected slider row (ADR-085 item 2, amended by ADR-098 results item 1;
/// Lightroom Classic, observed 2026-10-17 on the user's Lightroom installation): `+`/`=` up and `-` down,
/// with Shift by the row's large step. **↑ and ↓ never step a slider** (Lightroom: they do nothing to a
/// hovered or selected slider), and ← and → always change the photo (ADR-085.1). Never with ⌘ (⌘= and ⌘−
/// are View ▸ Zoom; ⌘↑/⌘↓ change the flag) or ⌃; Option does not matter (it adds the diagnostic).
/// Pure, so it is tested without a window.
public enum SliderKeyRule {
    /// The step a key-down asks of the selected row, or nil. `base` is the key's character on the current
    /// layout without any modifier (`NSEvent.characters(byApplyingModifiers: [])`), so `=` and Shift+`=` are
    /// the same key and a layout with its own `+` key works without Shift. `keyCode` is only used to refuse
    /// the arrow keys, whatever character a layout gives them.
    public static func step(base: String?, keyCode: UInt16 = 0, shift: Bool, command: Bool, control: Bool) -> (direction: Int, large: Bool)? {
        guard !command, !control, !arrowKeyCodes.contains(keyCode) else { return nil }
        switch base {
        case "=", "+": return (1, shift)
        case "-": return (-1, shift)
        default: return nil
        }
    }

    /// ←, →, ↓, ↑ (`kVK_LeftArrow` … `kVK_UpArrow`): never a slider step.
    public static let arrowKeyCodes: Set<UInt16> = [123, 124, 125, 126]
}
