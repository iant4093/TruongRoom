import PhotoDomain
import Testing
@testable import PhotoApplication

/// ADR-098 results item 5 (Lightroom Classic, observed): a selected tone-curve point's Output moves by 1
/// per ↑/↓ press on the 0…255 scale, and ←/→ change the photo even with a point selected.
@Suite("Curve key rule (ADR-098 item 5)")
struct CurveKeyRuleTests {
    @Test("A focused curve control keeps only ↑, ↓ and Escape, and only with a selection")
    func keptKeys() {
        for code in [CurveKeyRule.upArrow, CurveKeyRule.downArrow, CurveKeyRule.escape] {
            #expect(CurveKeyRule.controlKeepsKey(keyCode: code, hasSelection: true), "\(code)")
            #expect(!CurveKeyRule.controlKeepsKey(keyCode: code, hasSelection: false), "\(code)")
        }
        // ← and → change the photo even with a point selected.
        for code in [CurveKeyRule.leftArrow, CurveKeyRule.rightArrow] {
            #expect(!CurveKeyRule.controlKeepsKey(keyCode: code, hasSelection: true), "\(code)")
            #expect(!CurveKeyRule.controlKeepsKey(keyCode: code, hasSelection: false), "\(code)")
        }
        // Z, J, W, V, = and − are never the curve control's.
        for code: UInt16 in [6, 38, 13, 9, 24, 27] {
            #expect(!CurveKeyRule.controlKeepsKey(keyCode: code, hasSelection: true), "\(code)")
        }
    }

    @Test("↑/↓ nudge the Output by 1 (Shift 5); ←/→ nudge nothing")
    func pointNudge() {
        #expect(CurveKeyRule.pointNudge(keyCode: CurveKeyRule.upArrow, shift: false) == 1)
        #expect(CurveKeyRule.pointNudge(keyCode: CurveKeyRule.downArrow, shift: false) == -1)
        #expect(CurveKeyRule.pointNudge(keyCode: CurveKeyRule.upArrow, shift: true) == 5)
        #expect(CurveKeyRule.pointNudge(keyCode: CurveKeyRule.downArrow, shift: true) == -5)
        #expect(CurveKeyRule.pointNudge(keyCode: CurveKeyRule.leftArrow, shift: false) == nil)
        #expect(CurveKeyRule.pointNudge(keyCode: CurveKeyRule.rightArrow, shift: true) == nil)
    }

    @Test("One ↑ press on a selected inner point: Output +1, Input unchanged, on the 0…255 scale")
    func nudgeOnACurve() throws {
        let knots = [CurveKnot(x: 0, y: 0), CurveKnot(x: 128, y: 120), CurveKnot(x: 255, y: 255)]
        let dy = try #require(CurveKeyRule.pointNudge(keyCode: CurveKeyRule.upArrow, shift: false))
        let moved = CurveEditing.moving(1, toX: knots[1].x, y: knots[1].y + dy, in: knots)
        #expect(moved[1] == CurveKnot(x: 128, y: 121))
        // At the top of the scale the nudge is clamped (y stays 255).
        let top = CurveEditing.moving(2, toX: 255, y: 255 + dy, in: knots)
        #expect(top[2] == CurveKnot(x: 255, y: 255))
    }

    @Test("The split bar: ↑ right, ↓ left; ←/→ are not the split bar's")
    func splitDirection() {
        #expect(CurveKeyRule.splitDirection(keyCode: CurveKeyRule.upArrow) == 1)
        #expect(CurveKeyRule.splitDirection(keyCode: CurveKeyRule.downArrow) == -1)
        #expect(CurveKeyRule.splitDirection(keyCode: CurveKeyRule.leftArrow) == nil)
        #expect(CurveKeyRule.splitDirection(keyCode: CurveKeyRule.rightArrow) == nil)
    }
}
