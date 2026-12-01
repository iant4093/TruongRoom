import Testing
@testable import PhotoApplication

/// ADR-098 results item 1 (Lightroom Classic, observed): `=`/`-` step the selected slider (Shift: the large step);
/// ↑/↓ do nothing to a slider and ←/→ change the photo, so no arrow is ever a slider step.
@Suite("Slider key rule (ADR-098 item 1)")
struct SliderKeyRuleTests {
    static func step(_ base: String?, _ code: UInt16 = 0, shift: Bool = false, command: Bool = false, control: Bool = false) -> String {
        SliderKeyRule.step(base: base, keyCode: code, shift: shift, command: command, control: control).map { "\($0.direction) \($0.large)" } ?? "nil"
    }

    @Test("= and + step up, - steps down; Shift is the large step")
    func plusMinus() {
        #expect(Self.step("=", 24) == "1 false")
        #expect(Self.step("+", 24) == "1 false", "a layout with its own + key")
        #expect(Self.step("=", 24, shift: true) == "1 true")
        #expect(Self.step("-", 27) == "-1 false")
        #expect(Self.step("-", 27, shift: true) == "-1 true")
    }

    @Test("No arrow is a slider step, with or without Shift (↑/↓ do nothing, ←/→ change the photo)")
    func arrows() {
        for code: UInt16 in [123, 124, 125, 126] {
            #expect(Self.step(nil, code) == "nil", "\(code)")
            #expect(Self.step(nil, code, shift: true) == "nil", "\(code) with Shift")
            // Whatever character a layout gives the arrow key, it is still not a step.
            #expect(Self.step("=", code) == "nil", "\(code) as =")
        }
        #expect(SliderKeyRule.arrowKeyCodes == [123, 124, 125, 126])
    }

    @Test("Never with ⌘ (View ▸ Zoom, the flag keys) or ⌃; other keys are not steps")
    func modifiers() {
        #expect(Self.step("=", 24, command: true) == "nil")
        #expect(Self.step("-", 27, control: true) == "nil")
        #expect(Self.step("z", 6) == "nil")
        #expect(Self.step(nil, 0) == "nil")
    }
}
