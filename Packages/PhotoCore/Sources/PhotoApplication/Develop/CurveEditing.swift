import Foundation
import PhotoContracts
import PhotoDomain

/// The editing rules of the point curve editor (S10–S15 brief section 7 "Curve editor"), pure and
/// main-actor-free so they are tested without a window. Every result is a valid point curve
/// (``ToneCurveValues/knotFault(_:)``): 2…64 knots, x from 0 to 255 and strictly increasing.
public enum CurveEditing {
    /// The index of the knot at `x`, or nil.
    public static func index(ofX x: Int, in knots: [CurveKnot]) -> Int? {
        knots.firstIndex { $0.x == x }
    }

    /// The knot nearest a point of the grid (both in 0…255 units), when it lies within `radius`
    /// units of it on both axes; the nearer in x wins, then the lower index.
    public static func nearestKnot(toX x: Double, y: Double, in knots: [CurveKnot], radius: Double) -> Int? {
        var best: Int?
        var bestDistance = Double.infinity
        for (index, knot) in knots.enumerated() {
            let dx = abs(Double(knot.x) - x)
            let dy = abs(Double(knot.y) - y)
            guard dx <= radius, dy <= radius else { continue }
            let distance = dx * dx + dy * dy
            if distance < bestDistance {
                best = index
                bestDistance = distance
            }
        }
        return best
    }

    /// The list with a knot added at the knot's x, and its index. Nil when the list already has
    /// 64 knots, a knot already sits at that x, or x is outside 1…254 (the end knots exist).
    public static func inserting(_ knot: CurveKnot, into knots: [CurveKnot]) -> (knots: [CurveKnot], index: Int)? {
        guard ToneCurveValues.isValid(knots), knots.count < ToneCurveValues.maximumKnots, knot.x > CurveKnot.minimum,
              knot.x < CurveKnot.maximum, index(ofX: knot.x, in: knots) == nil,
              let position = knots.firstIndex(where: { $0.x > knot.x })
        else { return nil }
        var next = knots
        next.insert(knot, at: position)
        return (next, position)
    }

    /// The list with one knot moved. An end knot keeps its x (0 or 255); an inner knot's x is
    /// clamped between its neighbors (their x ± 1), so the order never changes. y is clamped to
    /// 0…255.
    public static func moving(_ index: Int, toX x: Int, y: Int, in knots: [CurveKnot]) -> [CurveKnot] {
        guard knots.indices.contains(index) else { return knots }
        var next = knots
        if index == 0 || index == knots.count - 1 {
            next[index] = CurveKnot(x: knots[index].x, y: y)
        } else {
            let clamped = min(max(x, knots[index - 1].x + 1), knots[index + 1].x - 1)
            next[index] = CurveKnot(x: clamped, y: y)
        }
        return next
    }

    /// The list without one inner knot; nil for an end knot (the ends cannot be removed).
    public static func removing(_ index: Int, from knots: [CurveKnot]) -> [CurveKnot]? {
        guard index > 0, index < knots.count - 1 else { return nil }
        var next = knots
        next.remove(at: index)
        return next
    }

    /// The list with one knot back on the identity line (`y = x`).
    public static func resettingToIdentity(_ index: Int, in knots: [CurveKnot]) -> [CurveKnot] {
        guard knots.indices.contains(index) else { return knots }
        var next = knots
        next[index] = CurveKnot(x: knots[index].x, y: knots[index].x)
        return next
    }

    /// "Point 3 of 5, input 128, output 130" (the accessibility value of one knot).
    public static func description(of index: Int, in knots: [CurveKnot]) -> String {
        guard knots.indices.contains(index) else { return "" }
        return "Point \(index + 1) of \(knots.count), input \(knots[index].x), output \(knots[index].y)"
    }
}

/// The final intent of one gesture on a point curve (one history step per gesture). A gesture
/// that ends on the knots it started from produces none.
public struct CurveEditIntent: Sendable, Hashable {
    public let variantID: VariantID
    public let baseHeadRevisionID: RevisionID
    public let gestureID: GestureID
    public let kind: EditGestureKind
    public let curve: CurveKind
    public let before: [CurveKnot]
    public let after: [CurveKnot]

    public init(variantID: VariantID, baseHeadRevisionID: RevisionID, gestureID: GestureID, kind: EditGestureKind, curve: CurveKind,
                before: [CurveKnot], after: [CurveKnot]) {
        self.variantID = variantID
        self.baseHeadRevisionID = baseHeadRevisionID
        self.gestureID = gestureID
        self.kind = kind
        self.curve = curve
        self.before = before
        self.after = after
    }

    /// The patch the durable command path receives: the whole knot list of the one curve.
    public var patch: EditPatch { .setToneCurve(curve, after) }
}

/// One gesture at a time on one point curve (the counterpart of ``SliderGestureTracker`` for a
/// knot list): a pointer drag of a knot (with the knot's insertion when the drag began on the
/// curve), a run of key steps, a typed input or output value, a deletion or a reset. Each change
/// updates the transient knots; mouse-up, 500 ms of key idle, focus loss or a photo or workspace
/// switch ends it with one intent (none when the knots did not change); Escape cancels it and
/// restores the knots it started from.
public struct CurveGestureTracker: Sendable, Hashable {
    public struct Gesture: Sendable, Hashable {
        public let id: GestureID
        public let kind: EditGestureKind
        public let variantID: VariantID
        public let baseHeadRevisionID: RevisionID
        public let curve: CurveKind
        public let before: [CurveKnot]
        public fileprivate(set) var current: [CurveKnot]
        /// Transient updates within the gesture.
        public fileprivate(set) var updates: Int

        /// The patch of the gesture's current knots (the transient recipe and the checkpoint).
        public var patch: EditPatch { .setToneCurve(curve, current) }
    }

    public private(set) var active: Gesture?

    public init() {}

    /// Begins a gesture. The caller ends an existing gesture first; a stray one is ended here
    /// and its intent returned in `ended`.
    public mutating func begin(
        kind: EditGestureKind, variantID: VariantID, baseHeadRevisionID: RevisionID, curve: CurveKind, knots: [CurveKnot]
    ) -> (gesture: Gesture, ended: CurveEditIntent?) {
        let ended = end()
        let gesture = Gesture(id: GestureID(), kind: kind, variantID: variantID, baseHeadRevisionID: baseHeadRevisionID, curve: curve,
                              before: knots, current: knots, updates: 0)
        active = gesture
        return (gesture, ended)
    }

    /// The transient knots changed (renders immediately; no intent yet). A list that is not a
    /// point curve is ignored.
    public mutating func update(_ knots: [CurveKnot]) {
        guard var gesture = active, ToneCurveValues.isValid(knots) else { return }
        gesture.current = knots
        gesture.updates += 1
        active = gesture
    }

    /// Ends the gesture: one intent when the knots changed, else nil.
    public mutating func end() -> CurveEditIntent? {
        guard let gesture = active else { return nil }
        active = nil
        guard gesture.current != gesture.before else { return nil }
        return CurveEditIntent(
            variantID: gesture.variantID, baseHeadRevisionID: gesture.baseHeadRevisionID, gestureID: gesture.id, kind: gesture.kind,
            curve: gesture.curve, before: gesture.before, after: gesture.current
        )
    }

    /// Escape: the gesture is abandoned; its curve and starting knots are returned (no intent).
    public mutating func cancel() -> (curve: CurveKind, before: [CurveKnot])? {
        guard let gesture = active else { return nil }
        active = nil
        return (gesture.curve, gesture.before)
    }
}
