import PhotoDomain
import Testing
@testable import PhotoApplication

/// ADR-098 results item 1: the Lens Corrections rows (profile amounts, Manual tab) step by 5 and, with Shift, by 20
/// (Lightroom's 4× on a 5-unit row; not observed on these rows, unverified).
@Suite("Lens Corrections row key steps (ADR-098 item 1)")
struct LensRowKeyStepTests {
    @Test("5 plain, 20 with Shift")
    func steps() {
        #expect(LensControls.keyboardStep == 5)
        #expect(LensControls.largeKeyboardStep == 20)
        #expect(LensControls.largeKeyboardStep == SliderKeySteps.large(LensControls.keyboardStep))
    }
}
