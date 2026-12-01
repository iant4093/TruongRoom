import Foundation
import PhotoContracts
import PhotoDomain

/// The final intent of one Exposure gesture (one history step per gesture; document 33).
/// Modifier-only changes and gestures that end on their starting value produce none. S05
/// submits it to the ``DurableEditService`` as `EditPatch.setExposure(after)`.
public struct ExposureEditIntent: Sendable, Hashable {
    public let variantID: VariantID
    /// The head revision the gesture started from (informational; the command's base is the
    /// predicted head when it is computed).
    public let baseHeadRevisionID: RevisionID
    public let gestureID: GestureID
    public let kind: EditGestureKind
    public let before: ExposureValue
    public let after: ExposureValue

    public init(variantID: VariantID, baseHeadRevisionID: RevisionID, gestureID: GestureID, kind: EditGestureKind,
                before: ExposureValue, after: ExposureValue) {
        self.variantID = variantID
        self.baseHeadRevisionID = baseHeadRevisionID
        self.gestureID = gestureID
        self.kind = kind
        self.before = before
        self.after = after
    }
}

/// One Exposure gesture at a time (S04 brief section 5.2; documents 26/28/33):
/// pointer-down (or the first key step, or a text entry, or a reset) begins it with its
/// `before` value; each change updates the transient value; mouse-up, 500 ms of key idle,
/// focus loss or a photo/workspace switch ends it with one intent (none when the value did
/// not change); Escape cancels it and restores `before`. Modifier changes never begin,
/// end or change a gesture.
public struct ExposureGestureTracker: Sendable, Hashable {
    public struct Gesture: Sendable, Hashable {
        public let id: GestureID
        public let kind: EditGestureKind
        public let variantID: VariantID
        public let baseHeadRevisionID: RevisionID
        public let before: ExposureValue
        public fileprivate(set) var current: ExposureValue
        /// Transient updates within the gesture (value log length).
        public fileprivate(set) var updates: Int
    }

    public private(set) var active: Gesture?

    public init() {}

    /// Begins a gesture. The caller ends an existing gesture first; a stray one is ended
    /// here and its intent returned in `ended`.
    public mutating func begin(kind: EditGestureKind, variantID: VariantID, baseHeadRevisionID: RevisionID, value: ExposureValue) -> (gesture: Gesture, ended: ExposureEditIntent?) {
        let ended = end()
        let gesture = Gesture(id: GestureID(), kind: kind, variantID: variantID, baseHeadRevisionID: baseHeadRevisionID,
                              before: value, current: value, updates: 0)
        active = gesture
        return (gesture, ended)
    }

    /// The transient value changed (renders immediately; no intent yet).
    public mutating func update(_ value: ExposureValue) {
        guard var gesture = active else { return }
        gesture.current = value
        gesture.updates += 1
        active = gesture
    }

    /// Ends the gesture: one intent when the value changed, else nil.
    public mutating func end() -> ExposureEditIntent? {
        guard let gesture = active else { return nil }
        active = nil
        guard gesture.current != gesture.before else { return nil }
        return ExposureEditIntent(
            variantID: gesture.variantID, baseHeadRevisionID: gesture.baseHeadRevisionID, gestureID: gesture.id,
            kind: gesture.kind, before: gesture.before, after: gesture.current
        )
    }

    /// Escape: the gesture is abandoned and its starting value returned (no intent).
    public mutating func cancel() -> ExposureValue? {
        guard let gesture = active else { return nil }
        active = nil
        return gesture.before
    }
}
