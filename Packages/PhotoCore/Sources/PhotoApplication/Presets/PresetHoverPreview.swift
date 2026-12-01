import PhotoDomain

/// The hover preview of a preset row (S22 brief section 8; documents 02, 12 and 33: "temporary
/// preview … leaving restores the current edit"), as a small state machine without timers or
/// views, so its rules are testable:
///
/// - the pointer must rest on a row for ``dwell`` (150 ms) before its preview is shown; moving
///   on within that time shows nothing;
/// - arrowing to a row with the keyboard shows its preview at once;
/// - leaving the row, Escape, a focus or workspace change, another photo, a gesture or an apply
///   ends the preview and restores the photo's own frame;
/// - a dwell that elapses for a row the pointer already left does nothing (its token is stale).
///
/// The machine only says *which* preset to preview or that the frame must be restored. The
/// Develop controller renders the head recipe plus the preset's supported settings as a
/// transient request: no command, checkpoint, history event or revision, and nothing written to
/// the on-disk preview cache.
public struct PresetHoverPreview: Sendable, Hashable {
    /// Seconds the pointer must rest on a row.
    public static let dwell = 0.150

    public enum Effect: Sendable, Hashable {
        case none
        /// Call ``dwellElapsed(token:)`` with this token after ``dwell`` seconds.
        case schedule(token: Int)
        case show(PresetID)
        case restore
    }

    /// The row under the pointer (or the focused row), whether or not its preview is shown yet.
    public private(set) var hovered: PresetID?
    /// The preset whose preview is on the canvas.
    public private(set) var shown: PresetID?
    private var token = 0

    public init() {}

    /// The pointer entered a row.
    public mutating func enter(_ presetID: PresetID) -> Effect {
        guard hovered != presetID else { return .none }
        hovered = presetID
        token += 1
        return .schedule(token: token)
    }

    /// The dwell timer of ``enter(_:)`` fired.
    public mutating func dwellElapsed(token fired: Int) -> Effect {
        guard fired == token, let hovered, shown != hovered else { return .none }
        shown = hovered
        return .show(hovered)
    }

    /// The pointer left a row. Leaving a row that is no longer the hovered one changes nothing.
    public mutating func leave(_ presetID: PresetID) -> Effect {
        guard hovered == presetID else { return .none }
        return cancel()
    }

    /// A row became the keyboard-focused row while the panel has focus: no dwell.
    public mutating func focus(_ presetID: PresetID) -> Effect {
        hovered = presetID
        token += 1
        guard shown != presetID else { return .none }
        shown = presetID
        return .show(presetID)
    }

    /// Escape, focus or workspace change, another photo, a gesture, an apply, a failed preview.
    public mutating func cancel() -> Effect {
        hovered = nil
        token += 1
        guard shown != nil else { return .none }
        shown = nil
        return .restore
    }
}
